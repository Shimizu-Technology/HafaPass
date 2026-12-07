# frozen_string_literal: true

require "digest"
require "timeout"

class EmailService
  # Local development and test never send real mail, so a reserved domain is safe.
  LOCAL_FROM_EMAIL = "tickets@example.test"
  class ProviderDisabled < StandardError; end
  class TransportContextChanged < StandardError; end
  class DispatchBlocked < MessageWirePayload::Unavailable; end
  class GuestChallengeIneligible < StandardError; end

  GUEST_CHALLENGE_SEND_FAILURES = [ProviderDisabled, MessageWirePayload::Unavailable,
    MessageDeliveryJob::UnknownProviderResult, Resend::Error, HTTParty::Error, SocketError, EOFError, IOError, SystemCallError,
    OpenSSL::SSL::SSLError, Net::HTTPBadResponse, Net::HTTPHeaderSyntaxError, Net::ProtocolError, JSON::ParserError].freeze
  # The guest privacy code is sent synchronously outside the ranked DB
  # transaction. HTTP timeouts bound each read, not the whole exchange, so a
  # slowly trickling response could otherwise stall the web worker far longer.
  # This caps the provider call's total wall-clock time; Timeout::Error leaves
  # the challenge inactive, marks the request blocked and the delivery failed
  # (non-replayable), and answers with the retryable 503.
  GUEST_CHALLENGE_SEND_DEADLINE = 15.seconds
  # Standard age-policy notices and their email copy keys; see age_policy_notice.
  AGE_POLICY_NOTICE_KEYS = {
    AgeRestrictions::Presenter::PHOTO_ID_NOTICE => "age_disclosure.photo_id_notice",
    AgeRestrictions::Presenter::NO_REFUND_NOTICE => "age_disclosure.no_refund_notice"
  }.freeze

  class << self
    def configured?
      ProviderRehearsal.email_enabled? || PlatformCapabilities.enabled?("resend_production")
    end

    # The sender is configuration: a deployed environment that can send mail
    # must name a verified MAILER_FROM_EMAIL rather than borrow a default domain.
    def from_email
      configured_from = ENV["MAILER_FROM_EMAIL"].to_s.strip.presence
      return configured_from if configured_from
      raise ProviderDisabled, "MAILER_FROM_EMAIL is required to send email in #{Rails.env}" if !Rails.env.local? && configured?

      LOCAL_FROM_EMAIL
    end

    def transport_context_digest
      credential = Resend.api_key
      credential = credential.call if credential.is_a?(Proc)
      Digest::SHA256.hexdigest(JSON.generate([
        "resend", Digest::SHA256.hexdigest(credential.to_s),
        ENV["PROVIDER_CONFIGURATION_REVISION"].to_s, Resend::Request::BASE_URL
      ]))
    end

    def verify_transport_context!(delivery)
      return if delivery.transport_context_digest.present? &&
        delivery.transport_context_digest == transport_context_digest

      raise TransportContextChanged, "The original email transport context requires reconciliation before retrying"
    end

    # Capture the exact recipient/body once; retries never regenerate access links.
    def prepare_delivery_payload(delivery)
      delivery.preparing_outbound_payload = true
      case delivery.template
      when "order_confirmation", "fulfillment_resend"
        send_order_confirmation(delivery.order, delivery: delivery)
      when "ticket_delivery"
        send_ticket_email(delivery.ticket, delivery: delivery)
      when "door_payment_link"
        order = delivery.order
        url = order.payments.sole.stripe_checkout_url
        subject = "Complete your HåfaPass box office payment"
        html = email_wrapper(subject) do
          %(<p>Your box office order for #{h(order.event.title)} is waiting for payment.</p>) +
            %(<p><a href="#{h(url)}">Pay securely on Stripe</a></p>) +
            %(<p>Show the box office your confirmation after paying so staff can give you your tickets.</p>)
        end
        deliver(to: delivery.recipient, subject: subject, html: html, tag: "door_payment_link", delivery: delivery)
      when "order_recovery"
        order_ids = Array(delivery.metadata["order_ids"]).map(&:to_i).select(&:positive?)
        truncated = delivery.metadata["truncated"] == true
        if order_ids.size > 1 || truncated
          send_order_recovery_list(order_ids.presence || [delivery.order_id].compact,
            recipient: delivery.recipient, delivery: delivery, truncated: truncated)
        else
          send_order_recovery(delivery.order, delivery: delivery)
        end
      when "event_change"
        change = EventChange.find(delivery.metadata.fetch("event_change_id"))
        send_event_change_notification(change, delivery.order, delivery: delivery)
      when "pass_event_change"
        change = EventChange.find(delivery.metadata.fetch("event_change_id"))
        effective_order = resolve_pass_event_change_target(delivery, change)&.fetch(:order) || delivery.order
        send_pass_event_change_notification(change, effective_order, delivery: delivery)
      when "event_update"
        send_event_update(delivery)
      when "refund_notification"
        send_refund_notification(delivery.order, delivery: delivery)
      when "guest_list"
        entry = GuestListEntry.find(delivery.metadata.fetch("guest_list_entry_id"))
        send_guest_list_notification(entry, delivery: delivery)
      when "waitlist_notification"
        entry = WaitlistEntry.find(delivery.metadata.fetch("waitlist_entry_id"))
        send_waitlist_notification(entry, delivery: delivery)
      when "ticket_transfer"
        transfer = TicketTransfer.find(delivery.metadata.fetch("ticket_transfer_id"))
        send_ticket_transfer(transfer, delivery: delivery)
      when "waiver_sign_link"
        link = WaiverSigningLink.find(delivery.metadata.fetch("waiver_signing_link_id"))
        send_waiver_sign_link(link, delivery: delivery)
      when "waiver_reminder"
        link = WaiverSigningLink.find(delivery.metadata.fetch("waiver_signing_link_id"))
        send_waiver_reminder(link, milestone: delivery.metadata["milestone"], delivery: delivery)
      when "waitlist_offer"
        offer = WaitlistOffer.find(delivery.metadata.fetch("waitlist_offer_id"))
        send_waitlist_offer(offer, delivery: delivery)
      when "platform_confirmation"
        html, subject = in_locale(AppLocale::DEFAULT) do
          link = "#{frontend_url}/email-confirm/#{ERB::Util.url_encode(delivery.metadata.fetch('token'))}"
          body = email_wrapper(t("alerts.confirm_title")) { %(<p>#{ht("alerts.confirm_intro")}</p><p><a href="#{h(link)}">#{ht("alerts.confirm_title")}</a></p><p>#{ht("alerts.confirm_expiry")}</p>) }
          [body, safe_subject(t("alerts.confirm_subject"))]
        end
        deliver(to: delivery.recipient, subject: subject, html: html, delivery: delivery)
      when "audience_mailing", "audience_test"
        send_audience_mailing(delivery)
      when "communication_campaign"
        send_communication_campaign(delivery)
      when "event_reminder"
        reminder = EventReminder.find(delivery.metadata.fetch("event_reminder_id"))
        send_event_reminder(reminder, delivery: delivery)
      when "ticket_reminder"
        send_ticket_reminder(delivery.order, event: delivery.event, delivery: delivery)
      when Sponsors::DeadlineReminders::TEMPLATE
        send_sponsor_deadline_reminder(delivery)
      when "verification_request"
        profile = OrganizerProfile.find(delivery.metadata.fetch("organizer_profile_id"))
        send_verification_request(profile, delivery.recipient, delivery: delivery)
      when "verification_decision"
        profile = OrganizerProfile.find(delivery.metadata.fetch("organizer_profile_id"))
        send_verification_decision(profile, delivery: delivery)
      when "payout_method_decision"
        send_payout_method_decision(delivery)
      when "refund_reconciliation_digest"
        send_refund_reconciliation_digest(delivery, delivery: delivery)
      when "organization_invitation"
        send_organization_invitation(delivery.organization_membership, delivery: delivery)
      when "guest_privacy_challenge"
        raise MessageWirePayload::Unavailable, "Guest challenge codes are sent only during issuance"
      when "privacy_request_confirmation"
        send_privacy_request_confirmation(delivery.privacy_request, delivery: delivery)
      when "platform_invitation"
        send_platform_invitation(delivery.platform_invitation, delivery: delivery)
      when "fee_change_notice"
        send_fee_change_notice(FeeChangeNotice.find(delivery.metadata.fetch("fee_change_notice_id")), delivery: delivery)
      when "age_restriction_notice"
        change = EventChange.find(delivery.metadata.fetch("event_change_id"))
        send_age_restriction_notice(change, delivery.order, delivery: delivery)
      when "pass_age_restriction_notice"
        change = EventChange.find(delivery.metadata.fetch("event_change_id"))
        send_age_restriction_notice(change, delivery.order, delivery: delivery, pass: true)
      else
        raise ArgumentError, "Unsupported message template"
      end
    ensure
      delivery.preparing_outbound_payload = false
    end

    def send_delivery_payload(delivery)
      raise MessageWirePayload::Unavailable, "Real email requires a durable MessageDelivery attempt" unless delivery

      if delivery.provider == "simulated"
        raise ProviderDisabled, "Production email cannot simulate a delivery" if Rails.env.production?

        return { simulated: true }
      end
      unless delivery.provider == "resend" && configured?
        raise ProviderDisabled, "The prepared email provider is unavailable"
      end

      dispatch_prepared_delivery(delivery)
    end

    # ── Async Methods (use these from controllers) ──────────────────
    # These enqueue background jobs for better performance

    def default_delivery_provider
      delivery_provider
    end

    def send_order_confirmation_async(order, requested_by: nil, template: "order_confirmation")
      return nil if order.nil? || order.roster_no_email? || order.roster_confirmation_held?
      return nil if MessageDelivery.roster_placeholder_email?(order.buyer_email)

      if order.user_id.nil? && order.guest_access_revoked_at.nil? && order.guest_access_expires_at.nil?
        GuestOrderAccess.issue!(order)
      end

      delivery = create_delivery(order: order, event: order.event, requested_by: requested_by, template: template,
        recipient: order.buyer_email, idempotency_key: template == "order_confirmation" ? "order-confirmation/#{order.id}" : nil)
      MessageDeliveryJob.perform_later(delivery.id)
      delivery
    rescue StandardError => e
      record_enqueue_failure(delivery, e)
      raise
    end

    def send_door_payment_link_async(order, requested_by:)
      delivery = create_delivery(order: order, event: order.event, requested_by: requested_by, template: "door_payment_link",
        recipient: order.buyer_email, idempotency_key: "door-payment-link/#{order.id}")
      MessageDeliveryJob.perform_later(delivery.id)
      delivery
    end

    def guest_challenge_recipient_suppressed?(destination, delivery)
      # An earlier check may already be in this request's SQL query cache.
      MessageDelivery.uncached do
        PrivacyEmailSuppression.for?(destination) || delivery&.suppressed_recipient?
      end
    end

    def send_guest_privacy_challenge_now(privacy_request, code, credential:, request_deadline: nil)
      request_deadline ||= PrivacyRequest.guest_challenge_request_deadline
      destination = PrivacyRequest.normalize_guest_email(privacy_request.requester_email)
      delivery = privacy_request.with_guest_challenge_locks(request_deadline: request_deadline) do |order|
        next unless privacy_request.guest_challenge_eligible_for?(order, credential: credential, destination: destination)

        create_delivery(privacy_request: privacy_request, template: PrivacyRequest::GUEST_CHALLENGE_TEMPLATE,
          recipient: destination, idempotency_key: privacy_request.guest_challenge_delivery_key)
      end
      raise GuestChallengeIneligible if delivery.nil? || delivery.suppressed?

      lease_token = nil
      lease_claimed = false
      expected_attempts = nil
      provider_io_started = false
      delivery.preparing_outbound_payload = true
      payload = send_guest_privacy_challenge(privacy_request, code: code, delivery: delivery)
      delivery.preparing_outbound_payload = false
      if delivery.provider == "resend"
        lease_token = SecureRandom.uuid
        delivery.with_lock do
          ensure_guest_challenge_sendable!(delivery)

          delivery.update!(
            provider: "resend",
            attempts: 1,
            provider_attempted_at: Time.current,
            provider_outcome_unknown: true,
            transport_context_digest: transport_context_digest,
            send_lease_token: lease_token,
            send_lease_expires_at: Time.current + GUEST_CHALLENGE_SEND_DEADLINE + 5.seconds
          )
          lease_claimed = true
          expected_attempts = delivery.attempts
        end

        provider_deadline = guest_challenge_dispatch_deadline!(privacy_request, delivery, payload,
          credential: credential, expected_lease_token: lease_token, expected_attempts: expected_attempts,
          request_deadline: request_deadline)

        provider_io_started = true
        response = Timeout.timeout(provider_deadline) do
          send_resend_email(payload, idempotency_key: delivery.idempotency_key)
        end
        response_data = Hash.try_convert(response) || {}
        provider_id = response_data[:id] || response_data["id"]
        unless provider_id.is_a?(String) && provider_id.present?
          raise MessageDeliveryJob::UnknownProviderResult, "Provider acceptance did not include a message ID"
        end

        delivery.with_lock do
          if delivery.content_replay_blocked? || delivery.privacy_redacted? ||
              MessageDeliveryJob.terminal?(delivery)
            raise MessageDeliveryJob::UnknownProviderResult,
              "Guest privacy challenge delivery state changed before acceptance settlement"
          end
          unless delivery.send_lease_token == lease_token &&
              delivery.send_lease_expires_at.present? &&
              delivery.attempts == expected_attempts
            raise MessageDeliveryJob::UnknownProviderResult,
              "Provider request lease changed; reconcile acceptance before replay"
          end

          now = Time.current
          delivery.update_with_finalization!(
            {
              status: :sent,
              provider_id: provider_id,
              sent_at: now,
              provider_outcome_unknown: false,
              send_lease_token: nil,
              send_lease_expires_at: nil
            },
            now: now
          )
        end
      else
        raise ProviderDisabled unless delivery.provider == "simulated" && Rails.env.local? && !Rails.env.production?

        settled = privacy_request.with_guest_challenge_locks(request_deadline: request_deadline) do |order|
          delivery.with_lock do
            ensure_guest_challenge_sendable!(delivery)
            verify_guest_challenge_recipient!(privacy_request, order, delivery, payload, credential)
            now = Time.current
            delivery.update_with_finalization!({ attempts: 1, status: :sent, sent_at: now }, now: now)
          end
        end
        raise GuestChallengeIneligible unless settled
      end
      delivery
    rescue GuestChallengeIneligible, Timeout::Error, PrivacyRequest::GuestChallengeLockTimeout, *GUEST_CHALLENGE_SEND_FAILURES => error
      if delivery&.persisted? && !delivery.suppressed?
        delivery.with_lock do
          next if MessageDeliveryJob.terminal?(delivery) || delivery.privacy_redacted? ||
            delivery.content_replay_blocked?

          owns_attempt = if lease_claimed
            delivery.send_lease_token == lease_token &&
              delivery.send_lease_expires_at.present? &&
              delivery.attempts == expected_attempts
          else
            delivery.send_lease_token.nil? &&
              !delivery.active_send_lease? &&
              delivery.attempts.zero? &&
              !delivery.provider_outcome_unknown? &&
              delivery.provider_attempted_at.nil?
          end
          next unless owns_attempt

          now = Time.current
          outcome_unknown = lease_claimed && provider_io_started ? delivery.provider_outcome_unknown : false
          legacy_unknown = delivery.provider == "resend" && delivery.provider_id.blank? &&
            delivery.provider_attempted_at.nil? && delivery.attempts.positive?
          failure_attrs = {
            status: MessageDelivery.statuses.fetch("failed"),
            last_error: error.class.name,
            failed_at: now,
            provider_outcome_unknown: outcome_unknown,
            send_lease_token: nil,
            send_lease_expires_at: nil,
            updated_at: now
          }
          if !outcome_unknown && !legacy_unknown && !delivery.live_guest_challenge?(now)
            failure_attrs[:content_finalized_at] = delivery.content_finalized_at || now
          end
          delivery.update_columns(failure_attrs)
        end
      end
      raise
    ensure
      delivery.preparing_outbound_payload = false if delivery
    end

    def ensure_guest_challenge_sendable!(delivery)
      if MessageDeliveryJob.terminal?(delivery) || delivery.privacy_redacted? ||
          delivery.content_replay_blocked? || delivery.undeliverable_recipient? ||
          delivery.attempts.positive? || delivery.provider_outcome_unknown? ||
          delivery.provider_attempted_at.present? || delivery.send_lease_token.present? || delivery.active_send_lease?
        raise MessageDeliveryJob::UnknownProviderResult,
          "Guest privacy challenge delivery was already attempted or closed"
      end
    end
    private :ensure_guest_challenge_sendable!

    def guest_challenge_dispatch_deadline!(privacy_request, delivery, payload, credential:, expected_lease_token:,
      expected_attempts:, request_deadline:)
      deadline = privacy_request.with_guest_challenge_locks(request_deadline: request_deadline) do |order|
        activation_lock_reserve = PrivacyRequest.guest_challenge_lock_timeout_ms / 1000.0
        remaining_for_provider = (request_deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)) - activation_lock_reserve
        unless remaining_for_provider.positive?
          raise Timeout::Error, "Guest privacy challenge request budget exhausted before provider send"
        end

        max_provider_deadline = [GUEST_CHALLENGE_SEND_DEADLINE.to_f, remaining_for_provider].min
        verify_transport_lease_fence!(delivery, expected_lease_token: expected_lease_token,
          expected_attempts: expected_attempts, max_deadline: max_provider_deadline,
          check_privacy_redacted: true) do
          unless configured? && (!Rails.env.staging? || ProviderRehearsal.email_payload_allowed?(payload))
            raise ProviderDisabled
          end

          verify_guest_challenge_recipient!(privacy_request, order, delivery, payload, credential)
        end
      end
      deadline || raise(GuestChallengeIneligible)
    end
    private :guest_challenge_dispatch_deadline!

    def verify_guest_challenge_recipient!(privacy_request, order, delivery, payload, credential)
      destination = PrivacyRequest.normalize_guest_email(payload.fetch("to"))
      unless privacy_request.matches_guest_challenge_delivery?(delivery, destination: destination) &&
          !guest_challenge_recipient_suppressed?(destination, delivery) &&
          privacy_request.guest_challenge_eligible_for?(order, credential: credential, destination: destination)
        raise GuestChallengeIneligible
      end
    end
    private :verify_guest_challenge_recipient!

    def send_guest_privacy_challenge(privacy_request, code:, delivery:)
      html, subject = in_locale(privacy_request_locale(privacy_request)) do
        subject = safe_subject(t("privacy.challenge_subject"))
        body = email_wrapper(subject) do
          "<p>#{ht('privacy.challenge_body', links: { code: "<strong>#{h(code)}</strong>" })}</p>"
        end
        [body, subject]
      end
      deliver(to: privacy_request.requester_email, subject: subject,
        html: html, tag: "privacy_request", delivery: delivery)
    end

    # A privacy request names an order only when the requester proved it is
    # theirs; its locale applies while the requester is still that order's
    # buyer. Account and anonymized requests have no recorded language: English.
    def privacy_request_locale(privacy_request)
      buyer_order_locale(privacy_request.order, privacy_request.requester_email)
    end

    def send_privacy_request_confirmation_async(privacy_request)
      delivery = create_delivery(privacy_request: privacy_request, template: "privacy_request_confirmation",
        recipient: privacy_request.requester_email, idempotency_key: "privacy-confirmation/#{privacy_request.id}")
      MessageDeliveryJob.perform_later(delivery.id)
      delivery
    end

    def send_privacy_request_confirmation(privacy_request, delivery: nil)
      return send_prepared_direct(delivery) if configured? && !delivery&.preparing_outbound_payload

      html, subject = in_locale(privacy_request_locale(privacy_request)) do
        subject = safe_subject(t("privacy.complete_subject"))
        text = privacy_request.kind == "access" ? t("privacy.access_ready") : t("privacy.deletion_done")
        if privacy_confirmation_partial?(privacy_request)
          subject = safe_subject(t("privacy.partial_subject"))
          text += " #{t('privacy.partial_note')}"
        end
        link = privacy_request.kind == "access" ?
          "<p><a href=\"#{ERB::Util.html_escape(PrivacyRequestAccess.url(privacy_request))}\">#{ht('privacy.download_export')}</a></p>" : ""
        [email_wrapper(subject) { "<p>#{ERB::Util.html_escape(text)}</p>#{link}" }, subject]
      end
      deliver(to: privacy_request.requester_email, subject: subject, html: html,
        tag: "privacy_request", delivery: delivery)
    end

    def privacy_confirmation_partial?(privacy_request)
      return privacy_request.status == "partially_completed" unless privacy_request.kind == "deletion"

      result = privacy_request.result.is_a?(Hash) ? privacy_request.result : {}
      manual_steps = Array(result["manual_steps"]).map(&:to_s).reject(&:blank?) -
        [PrivacyRequestProcessor::CONFIRMATION_CLEANUP_MANUAL_STEP]
      pending_external = Array(result["pending_external_cleanup_steps"]).map(&:to_s).reject(&:blank?)
      return true if manual_steps.any? || pending_external.any?

      interim_pending = result["confirmation_handoff_pending"] == true ||
        result["confirmation_cleanup_pending"] == true ||
        result["execution_audit_pending"] == true
      return false if interim_pending

      privacy_request.status == "partially_completed"
    end

    def send_ticket_email_async(ticket, requested_by: nil)
      recipient = ticket&.attendee_email.to_s.strip
      return nil if recipient.blank? || MessageDelivery.roster_placeholder_email?(recipient)
      return nil if ticket.order&.roster_confirmation_held? || ticket.order&.roster_no_email?

      delivery = create_delivery(ticket: ticket, order: ticket.order, event: ticket.event, requested_by: requested_by,
        template: "ticket_delivery", recipient: recipient)
      MessageDeliveryJob.perform_later(delivery.id)
      delivery
    rescue StandardError => e
      record_enqueue_failure(delivery, e)
      raise
    end

    def send_order_recovery_async(order_or_orders, truncated: false, idempotency_key: nil)
      orders = Array(order_or_orders).compact.reject(&:roster_generic_recovery_blocked?)
      return nil if orders.empty?

      primary = orders.first
      recipient = orders.size > 1 ? primary.buyer_email.to_s.strip.downcase : primary.buyer_email
      return nil if recipient.blank? || MessageDelivery.placeholder_email?(recipient)

      metadata = orders.size > 1 ? { "order_ids" => orders.map(&:id) } : {}
      metadata["truncated"] = true if truncated
      delivery = create_delivery(order: primary, event: primary.event, template: "order_recovery",
        recipient: recipient, metadata: metadata, idempotency_key: idempotency_key)
      MessageDeliveryJob.perform_later(delivery.id) if delivery.queued?
      delivery
    rescue StandardError => e
      record_enqueue_failure(delivery, e)
      raise
    end

    def send_event_change_notifications_async(change)
      return unless change && EventChange::TYPES.include?(change.change_type)

      if change.change_type == "age_restriction_changed"
        return send_age_restriction_notice_async(change)
      end

      recipients = EventNotices::Recipients.new(change.event, cancellation: change.change_type == "cancelled",
        cutoff: change.occurred_at).call
      recipients.each do |key, target|
        pass = target.audience.start_with?("pass_")
        metadata = { event_change_id: change.id, audience: target.audience }
        metadata[:pass_event_id] = target.order.event_id if pass
        delivery = create_delivery(order: target.order, ticket: target.ticket, event: change.event,
          template: pass ? "pass_event_change" : "event_change", recipient: target.email, metadata: metadata,
          idempotency_key: "event-change/#{change.id}/#{target.ticket ? Digest::SHA256.hexdigest(key) : key}")
        job = change.notice_at.future? ? MessageDeliveryJob.set(wait_until: change.notice_at) : MessageDeliveryJob
        job.perform_later(delivery.id)
      end
    end

    def send_event_update_notifications_async(update)
      recipients = EventNotices::Recipients.new(update.event, cutoff: update.created_at, broadcast: true).call
      recipients.each do |email, target|
        delivery = create_delivery(order: target.order, ticket: target.ticket, event: update.event,
          requested_by: update.actor_user, template: "event_update", recipient: email,
          metadata: { event_update_id: update.id },
          idempotency_key: "event-update/#{update.id}/#{Digest::SHA256.hexdigest(email)}")
        MessageDeliveryJob.perform_later(delivery.id)
      end
      recipients.size
    end

    def send_age_restriction_notice_async(change)
      rules = change.after_data.to_h["rules"]
      return unless rules.is_a?(Array) && rules.any?

      selling_type_ids = rules.map { |r| r["selling_ticket_type_id"] }.compact.uniq
      admission_event = change.event
      return if selling_type_ids.empty?

      recipients = AgeRuleCutoffs::NoticeRecipients.new(
        admission_event: admission_event,
        selling_ticket_type_ids: selling_type_ids,
        cutoff: change.occurred_at
      ).call

      recipients.each do |key, target|
        pass = target.audience.start_with?("pass_")
        template = pass ? "pass_age_restriction_notice" : "age_restriction_notice"
        metadata = { event_change_id: change.id, audience: target.audience }
        metadata[:pass_event_id] = target.order.event_id if pass
        delivery = create_delivery(
          order: target.order, ticket: target.ticket, event: admission_event,
          template: template, recipient: target.email, metadata: metadata,
          idempotency_key: "age-notice/#{change.id}/#{target.ticket ? Digest::SHA256.hexdigest(key) : key}"
        )
        MessageDeliveryJob.perform_later(delivery.id)
      end
      recipients.size
    end

    def eligible_pass_event_change_children(change)
      EventNotices::Recipients.new(change.event, cancellation: change.change_type == "cancelled",
        cutoff: change.occurred_at).pass_children
    end

    def pass_event_change_eligible?(delivery, change)
      resolve_pass_event_change_target(delivery, change).present?
    end

    # Holder and legacy email-keyed buyer deliveries can still move to an
    # eligible order. New buyer deliveries belong to one order for their lifetime.
    def resolve_pass_event_change_target(delivery, change)
      recipient = delivery.recipient.to_s.strip.downcase
      return nil if recipient.blank?

      audience = delivery.metadata.to_h["audience"].presence || (delivery.ticket_id.present? ? "pass_holder" : "pass_buyer")
      target = current_pass_event_change_target(delivery, change, recipient: recipient, audience: audience)
      return target if target || delivery.idempotency_key == "event-change/#{change.id}/#{EventNotices::Recipients.buyer_key(delivery.order_id)}"

      fallback_pass_event_change_target(change, recipient: recipient, audience: audience)
    end

    def current_pass_event_change_target(delivery, change, recipient:, audience:)
      order = Order.includes(:disputes).find_by(id: delivery.order_id)
      return nil unless order && (order.completed? || order.partially_refunded?) && !order.ticket_access_blocked?

      scope = eligible_pass_event_change_children(change).where(order_id: order.id)
      if audience == "pass_holder"
        scope = scope.where(id: delivery.ticket_id) if delivery.ticket_id.present?
        ticket = scope.order(:id).find { |candidate| pass_holder_matches_recipient?(candidate, order, recipient) }
        return { order: order, ticket: ticket } if ticket
      else
        return nil unless order.buyer_email.to_s.strip.downcase == recipient
        return { order: order, ticket: nil } if scope.exists?
      end

      nil
    end
    private :current_pass_event_change_target

    def fallback_pass_event_change_target(change, recipient:, audience:)
      if audience == "pass_holder"
        candidate = eligible_pass_event_change_children(change)
          .where("LOWER(BTRIM(tickets.holder_email)) = :email OR LOWER(BTRIM(tickets.attendee_email)) = :email", email: recipient)
          .includes(order: :disputes)
          .order("orders.id ASC, tickets.id ASC")
          .find do |ticket|
            !ticket.order.ticket_access_blocked? && pass_holder_matches_recipient?(ticket, ticket.order, recipient)
          end
        return { order: candidate.order, ticket: candidate } if candidate
      else
        candidate = eligible_pass_event_change_children(change)
          .where("LOWER(BTRIM(orders.buyer_email)) = ?", recipient)
          .includes(order: :disputes)
          .order("orders.id ASC, tickets.id ASC")
          .find { |ticket| !ticket.order.ticket_access_blocked? }
        return { order: candidate.order, ticket: nil } if candidate
      end

      nil
    end
    private :fallback_pass_event_change_target

    def pass_holder_matches_recipient?(ticket, order, recipient)
      EventNotices::Recipients.holder_emails(ticket, order).any? { |raw| raw.to_s.strip.downcase == recipient }
    end
    private :pass_holder_matches_recipient?

    def send_refund_notification_async(order, refund:)
      unless refund.order_id == order.id && refund.succeeded?
        raise ArgumentError, "Refund notification requires a successful refund for this order"
      end

      delivery = create_delivery(order: order, event: order.event, template: "refund_notification",
        recipient: order.buyer_email, metadata: { refund_id: refund.id },
        idempotency_key: "refund-notification/#{refund.id}")
      MessageDeliveryJob.perform_later(delivery.id)
      delivery
    end

    def send_refund_reconciliation_digest_async(items, date: Date.current)
      return [] if items.empty?

      event = Event.find(items.first.fetch(:event_id))
      snapshot = items.first(100).map do |item|
        item.slice(:type, :id, :order_reference, :event_title, :status, :amount_cents, :overdue, :next_action)
      end
      admins = User.where(role: :admin).where.not(email: [nil, ""]).order(:id).to_a
        .uniq { |admin| admin.email.downcase }
      admins.map do |admin|
        delivery = create_delivery(event: event, template: "refund_reconciliation_digest", recipient: admin.email,
          metadata: { date: date.iso8601, count: items.length, items: snapshot },
          idempotency_key: "refund-reconciliation-digest/#{date.iso8601}/#{admin.id}")
        MessageDeliveryJob.perform_later(delivery.id) if delivery.queued?
        delivery
      end
    end

    def send_refund_reconciliation_digest(message, delivery: nil)
      count = message.metadata.fetch("count")
      list = message.metadata.fetch("items").map do |item|
        "<li>#{ERB::Util.html_escape(item.fetch('order_reference'))} — " \
          "#{ERB::Util.html_escape(item.fetch('event_title'))}: " \
          "#{ERB::Util.html_escape(item.fetch('status').tr('_', ' '))} " \
          "($#{format('%.2f', item.fetch('amount_cents').to_i / 100.0)})</li>"
      end.join
      html = "<h2>Refunds needing attention</h2><p>#{count} unresolved item(s). " \
        "Review the reconciliation queue before releasing related payouts.</p><ul>#{list}</ul>" \
        "<p><a href=\"#{frontend_url}/admin/refund_reconciliation\">Open refund reconciliation</a></p>"
      deliver(to: message.recipient, subject: "Refund reconciliation: #{count} item(s) need attention",
        html: html, tag: "refund_reconciliation", delivery: delivery)
    end

    def send_guest_list_notification_async(guest_entry)
      return unless guest_entry.guest_email.present?

      delivery = create_delivery(event: guest_entry.event, template: "guest_list", recipient: guest_entry.guest_email,
        metadata: { guest_list_entry_id: guest_entry.id }, idempotency_key: "guest-list/#{guest_entry.id}")
      MessageDeliveryJob.perform_later(delivery.id)
      delivery
    end

    def send_waitlist_notification_async(waitlist_entry)
      return unless waitlist_entry.email.present?

      delivery = create_delivery(event: waitlist_entry.event, template: "waitlist_notification",
        recipient: waitlist_entry.email,
        metadata: { waitlist_entry_id: waitlist_entry.id, notified_at: waitlist_entry.notified_at&.iso8601(6) }.merge(commercial_metadata(waitlist_entry.event)),
        idempotency_key: "waitlist-notification/#{waitlist_entry.id}/#{waitlist_entry.notified_at&.iso8601(6)}")
      MessageDeliveryJob.perform_later(delivery.id)
      delivery
    end

    def send_ticket_transfer_async(transfer)
      delivery = create_delivery(ticket: transfer.ticket, order: transfer.ticket.order, event: transfer.ticket.event,
        template: "ticket_transfer", recipient: transfer.recipient_email,
        metadata: { ticket_transfer_id: transfer.id, token_version: transfer.token_version },
        idempotency_key: "ticket-transfer/#{transfer.id}")
      MessageDeliveryJob.perform_later(delivery.id)
      delivery
    end

    def send_waiver_sign_link_async(link, requested_by: nil, resend: false)
      return nil if link.nil? || link.recipient_email.blank? || MessageDelivery.placeholder_email?(link.recipient_email)

      key = resend ? "waiver-sign-link/#{link.id}/resend/#{SecureRandom.uuid}" : "waiver-sign-link/#{link.id}"
      delivery = create_delivery(
        ticket: link.ticket,
        order: link.order,
        event: link.event,
        requested_by: requested_by,
        template: "waiver_sign_link",
        recipient: link.recipient_email,
        metadata: { waiver_signing_link_id: link.id, resend: resend },
        idempotency_key: key
      )
      MessageDeliveryJob.perform_later(delivery.id)
      delivery
    rescue StandardError => e
      record_enqueue_failure(delivery, e)
      Rails.logger.error("[EmailService] Failed to enqueue waiver sign link: #{e.message}")
      delivery
    end

    def send_waiver_reminder_async(link, milestone:)
      return nil if link.nil? || link.recipient_email.blank? || MessageDelivery.placeholder_email?(link.recipient_email)

      delivery = create_delivery(
        ticket: link.ticket,
        order: link.order,
        event: link.event,
        template: "waiver_reminder",
        recipient: link.recipient_email,
        metadata: { waiver_signing_link_id: link.id, milestone: milestone.to_s },
        idempotency_key: "waiver-reminder/#{link.id}/#{milestone}"
      )
      MessageDeliveryJob.perform_later(delivery.id)
      delivery
    rescue StandardError => e
      record_enqueue_failure(delivery, e)
      Rails.logger.error("[EmailService] Failed to enqueue waiver reminder: #{e.message}")
      delivery
    end

    def send_waitlist_offer_async(offer, idempotency_key: "waitlist-offer/#{offer.id}")
      delivery = create_delivery(event: offer.event, template: "waitlist_offer",
        recipient: offer.waitlist_entry.email,
        metadata: { waitlist_offer_id: offer.id }.merge(commercial_metadata(offer.event)),
        idempotency_key: idempotency_key)
      MessageDeliveryJob.perform_later(delivery.id)
      delivery
    end

    def send_event_reminder_async(reminder)
      delivery = create_delivery(event: reminder.event, requested_by: reminder.user, template: "event_reminder",
        recipient: reminder.user.email,
        metadata: { event_reminder_id: reminder.id, scheduled_for: reminder.remind_at.iso8601(6) },
        idempotency_key: "event-reminder/#{reminder.id}/#{reminder.remind_at.utc.strftime('%Y%m%d%H%M%S%6N')}")
      MessageDeliveryJob.perform_later(delivery.id)
      delivery
    rescue StandardError => e
      record_enqueue_failure(delivery, e)
      raise
    end

    def send_ticket_reminder_async(order, event: nil, tickets: nil, payment_mode: nil, at: Time.current)
      return nil unless TicketReminders::Eligibility.enabled?

      target_event = event || order&.event
      reason = TicketReminders::Eligibility.order_ineligibility_reason(
        order,
        event: target_event,
        tickets: tickets,
        payment_mode: payment_mode,
        at: at,
        require_window: false
      )
      return nil if reason.present?

      key = TicketReminders::Eligibility.idempotency_key(order: order, event: target_event)
      delivery = begin
        create_delivery(
          order: order,
          event: target_event,
          template: TicketReminders::Eligibility::TEMPLATE,
          recipient: order.buyer_email,
          metadata: {
            "event_starts_at" => target_event.starts_at.utc.iso8601,
            "reminder_window" => "24_48h"
          },
          idempotency_key: key
        )
      rescue ActiveRecord::RecordNotUnique
        MessageDelivery.find_by!(idempotency_key: key)
      end

      if delivery.previously_new_record? && delivery.queued?
        MessageDeliveryJob.perform_later(delivery.id)
      end
      delivery
    rescue StandardError => e
      record_enqueue_failure(delivery, e)
      Rails.logger.error("[EmailService] Failed to enqueue ticket reminder: #{e.class}")
      delivery
    end

    # Journals the reminder inside the caller's package transaction. The caller
    # enqueues it after commit; the deadline is frozen in the metadata.
    def journal_sponsor_deadline_reminder(package, event:, recipient:, key:)
      create_delivery(event: event, sponsor_package: package, template: Sponsors::DeadlineReminders::TEMPLATE,
        recipient: recipient, idempotency_key: key,
        metadata: { "claim_deadline_at" => Sponsors::DeadlineReminders.deadline_value(package.claim_deadline_at),
                    "reminder_window" => "24h" })
    end

    # Tells every platform administrator an organizer asked to be verified,
    # which is what lets their published events sell in production.
    # Attach the latest event when one exists; requests without events still notify admins.
    def send_verification_request_async(profile, updated: false)
      requested_at = profile.verification_requested_at || Time.current
      event = profile.events.order(created_at: :desc).first
      owner_membership = profile.organization.organization_memberships.effective.find_by(role: :owner) unless event
      admins = User.where(role: :admin).where.not(email: [nil, ""]).order(:id).to_a.uniq { |admin| admin.email.downcase }
      admins.each do |admin|
        delivery = nil
        delivery = create_delivery(event: event, organization_membership: owner_membership,
          requested_by: profile.user, template: "verification_request",
          recipient: admin.email,
          metadata: { organizer_profile_id: profile.id, requested_at: requested_at.iso8601(6), updated: updated },
          idempotency_key: "verification-request/#{profile.id}/v#{profile.verification_request_version}/#{admin.id}")
        MessageDeliveryJob.perform_later(delivery.id)
      rescue StandardError => e
        record_enqueue_failure(delivery, e) if delivery
        Rails.logger.error("[VerificationRequest] Unable to queue profile=#{profile.id}: #{e.class}")
      end
    end

    def send_verification_decision_async(profile)
      recipient = profile.organization.organization_memberships.effective.find_by(role: :owner)&.user&.email || profile.user&.email
      return if recipient.blank?

      event = profile.events.order(created_at: :desc).first
      delivery = create_delivery(event: event, requested_by: profile.verified_by_user,
        template: "verification_decision", recipient: recipient,
        metadata: { organizer_profile_id: profile.id, status: profile.verification_status,
          note: profile.verification_notes, decided_at: Time.current.iso8601(6) })
      MessageDeliveryJob.perform_later(delivery.id)
      delivery
    rescue StandardError => e
      record_enqueue_failure(delivery, e) if delivery
      Rails.logger.error("[VerificationDecision] Unable to queue profile=#{profile.id}: #{e.class}")
    end

    def send_payout_method_decision_async(review)
      organization = review.connected_account.organization
      owner = organization.organization_memberships.effective.find_by(role: :owner)
      recipient = owner&.user&.email || organization.organizer_profile&.user&.email
      return if recipient.blank?

      delivery = create_delivery(event: organization.events.order(:id).first, organization_membership: owner,
        requested_by: review.actor_user, template: "payout_method_decision", recipient: recipient,
        idempotency_key: "payout-method-decision/#{review.id}", metadata: {
          organization_name: organization.name, decision: review.decision, note: review.reason,
          payout_method: review.connected_account.provider == "check" ? "check" : "bank transfer",
          review_by: review.expires_at.to_date.iso8601, payment_readiness_review_id: review.id
        })
      MessageDeliveryJob.perform_later(delivery.id)
      delivery
    end

    def send_payout_method_decision(delivery)
      approved = delivery.metadata.fetch("decision") == "approval"
      heading = approved ? "Your payout method is approved" : "Please update your payout details"
      body = approved ? "Approved — paid tickets can go on sale. Event setup, organizer verification and other sales requirements still apply." :
        "Review the HåfaPass note below, then update How you get paid in your organizer settings."
      html = email_wrapper(heading) do
        <<~HTML
          <h2>#{h(heading)}</h2>
          <p>#{h(delivery.metadata.fetch("organization_name"))} · #{h(delivery.metadata.fetch("payout_method"))}</p>
          <p>#{h(body)}</p>
          #{delivery.metadata["note"].present? ? "<p>HåfaPass note: #{h(delivery.metadata['note'])}</p>" : ""}
          #{approved ? "<p>Review by #{h(delivery.metadata.fetch('review_by'))}. Changing your payout details or W-9 requires a new approval.</p>" : ""}
          <p><a href="#{h(frontend_url)}/dashboard/settings">Open organizer settings</a></p>
        HTML
      end
      deliver(to: delivery.recipient, subject: safe_subject(heading), html: html,
        tag: "payout_method_decision", delivery: delivery)
    end

    def send_verification_decision(profile, delivery: nil)
      status = delivery.metadata.fetch("status")
      note = delivery.metadata["note"].to_s
      subject, heading, body = case status
      when "verified"
        ["Your organizer account is verified", "Your organizer account is verified",
          "Eligible published events can now appear publicly. Ticket sales still depend on event setup, sales dates, availability and any holds."]
      when "rejected"
        ["Your organizer verification needs an update", "Please update your verification request",
          "Review the note below, then resubmit from your dashboard."]
      else
        ["Your HåfaPass organizer account is suspended", "Your organizer account is suspended",
          "Your events are no longer public and new ticket sales are paused. Existing buyer tickets remain valid. Contact support for help."]
      end
      links = if status == "verified"
        profile.events.merge(Event.publicly_visible).order(:starts_at).map do |event|
          %(<li><a href="#{h(PublicSiteUrl.event(event))}">#{h(event.title)}</a></li>)
        end.join
      end
      held_events = status == "verified" && profile.events.published.where.not(id: profile.events.merge(Event.publicly_visible).select(:id)).exists?
      html = email_wrapper(heading) do
        <<~HTML
          <h2>#{h(heading)}</h2>
          <p>#{h(body)}</p>
          #{note.present? ? "<p>HåfaPass note: #{h(note)}</p>" : ""}
          #{links.present? ? "<ul>#{links}</ul>" : ""}
          #{held_events ? "<p>Some events need attention. Review them in your dashboard.</p>" : ""}
          <p><a href="#{h(frontend_url)}/dashboard">Open your dashboard</a></p>
        HTML
      end
      deliver(to: delivery.recipient, subject: safe_subject(subject), html: html,
        tag: "verification_decision", delivery: delivery, organizer_profile_id: profile.id)
    end

    def send_fee_change_notice_async(notice)
      delivery = create_delivery(event: notice.event, requested_by: notice.fee_change.created_by,
        template: "fee_change_notice", recipient: notice.recipient_email,
        metadata: { fee_change_notice_id: notice.id }, idempotency_key: "fee-change-notice/#{notice.id}")
      MessageDeliveryJob.perform_later(delivery.id)
      delivery
    rescue StandardError => e
      record_enqueue_failure(delivery, e)
      raise
    end

    def send_fee_change_notice(notice, delivery: nil)
      change = notice.fee_change
      old_example = notice.example(change.old_terms)
      new_example = notice.example(change.new_terms)
      format_terms = lambda do |terms|
        "#{terms.fetch('service_fee_percent')}% + #{money(terms.fetch('service_fee_flat_cents'))} per paid ticket; " \
          "#{terms.fetch('processing_fee_bearer') == 'platform' ? 'Card processing paid by HåfaPass' : 'Card processing deducted from your proceeds'}; payouts #{terms.fetch('payout_schedule_text')}"
      end
      html = email_wrapper("Scheduled fee change") do
        <<~HTML
          <h2>Fee terms are changing for #{h(notice.organization.name)}</h2>
          <p>Your current terms: #{h(format_terms.call(change.old_terms))}.</p>
          <p>New terms from #{h(change.effective_at.in_time_zone('Pacific/Guam').strftime('%B %-d, %Y at %-I:%M %p Guam time'))}: #{h(format_terms.call(change.new_terms))}.</p>
          <p>For a $25.00 ticket with your current fee choice, the buyer total changes from
          <strong>#{money(old_example.fetch(:all_in_price_cents))}</strong> (includes #{money(old_example.fetch(:service_fee_cents))} service fee)
          to <strong>#{money(new_example.fetch(:all_in_price_cents))}</strong> (includes #{money(new_example.fetch(:service_fee_cents))} service fee).</p>
          <p>Orders placed before the effective date keep their recorded fee terms. You can acknowledge this notice in your organizer dashboard; sales continue while it is unacknowledged.</p>
          <p><a href="#{frontend_url}/dashboard">Open dashboard</a></p>
        HTML
      end
      deliver(to: notice.recipient_email, subject: safe_subject("Upcoming HåfaPass fee change"), html: html,
        tag: "fee_change_notice", delivery: delivery, fee_change_notice_id: notice.id)
    end

    def send_verification_request(profile, recipient, delivery: nil)
      name = ERB::Util.html_escape(profile.business_name)
      updated = delivery&.metadata&.fetch("updated", false)
      html = <<~HTML
        <div style="font-family: -apple-system, BlinkMacSystemFont, 'Segoe UI', sans-serif; max-width: 560px; margin: 0 auto; padding: 24px;">
          <h2 style="color: #1f2937; margin: 0 0 12px; font-size: 20px;">#{name} #{updated ? 'updated a verification request' : 'asked to be verified'}</h2>
          <p style="color: #4b5563; margin: 0 0 20px;">Review this organizer so eligible published events can become public. Ticket sales still depend on event setup, sales dates, availability and any holds.</p>
          <p>Phone: #{h(profile.verification_phone)}<br>Website or social link: #{h(profile.verification_link)}</p>
          <p>Note from the organizer: #{h(profile.verification_request_note.presence || "None")}</p>
          <p><a href="#{frontend_url}/admin" style="display:inline-block;background:#0e7c7b;color:white;padding:12px 24px;border-radius:10px;text-decoration:none">Open the admin dashboard</a></p>
        </div>
      HTML
      deliver(to: recipient, subject: safe_subject("#{updated ? 'Updated request' : 'Verification requested'}: #{profile.business_name}"), html: html,
        tag: "verification_request", delivery: delivery, organizer_profile_id: profile.id)
    end

    # Invitations are best-effort mail: the invitation itself is already saved
    # and the inviter can always copy the secure link instead.
    def send_organization_invitation_async(membership, requested_by: nil)
      delivery = create_delivery(organization_membership: membership, requested_by: requested_by,
        template: "organization_invitation", recipient: membership.invited_email,
        metadata: { invitation_version: membership.invitation_version },
        idempotency_key: "organization-invitation/#{membership.id}/v#{membership.invitation_version}")
      MessageDeliveryJob.perform_later(delivery.id)
      delivery
    rescue StandardError => e
      record_enqueue_failure(delivery, e)
      Rails.logger.error("[OrganizationInvitation] Unable to queue membership=#{membership.id}: #{e.class}")
      delivery
    end

    def send_platform_invitation_async(invitation, requested_by: nil)
      delivery = create_delivery(platform_invitation: invitation, requested_by: requested_by,
        template: "platform_invitation", recipient: invitation.email,
        metadata: { invitation_version: invitation.invitation_version },
        idempotency_key: "platform-invitation/#{invitation.id}/v#{invitation.invitation_version}")
      MessageDeliveryJob.perform_later(delivery.id)
      delivery
    rescue StandardError => e
      record_enqueue_failure(delivery, e)
      Rails.logger.error("[PlatformInvitation] Unable to queue invitation=#{invitation.id}: #{e.class}")
      delivery
    end

    # ── Order Confirmation ──────────────────────────────────────────
    def send_order_confirmation(order, delivery: nil)
      return nil if order.nil? || order.roster_no_email? || order.roster_confirmation_held? || MessageDelivery.roster_placeholder_email?(order.buyer_email)
      return send_prepared_direct(delivery) if configured? && !delivery&.preparing_outbound_payload

      event = order.event
      tickets = order.tickets.includes(:event, :ticket_type, :parent_ticket).reject { |ticket| ticket.transferred_away_from?(order) }
      catalog_items = order.order_items.includes(:catalog_item).reject(&:item_ticket?).sort_by(&:id)
      catalog_only = catalog_items.any? && order.order_items.none?(&:item_ticket?) && tickets.empty?
      pdfs = TicketEmailAttachments.plan(tickets)
      current_details = delivery&.template == "fulfillment_resend" ||
        tickets.reject(&:pass_parent?).any? { |ticket| !ticket.admission_allowed? }
      html, subject = in_locale(order.locale) do
        key = if current_details
          "order_confirmation.current_subject"
        elsif catalog_only
          "order_confirmation.catalog_subject"
        else
          "order_confirmation.subject"
        end
        [build_order_confirmation_html(order, event, tickets, pdfs: pdfs, current_details: current_details,
          catalog_items: catalog_items, catalog_only: catalog_only, delivery: delivery),
          safe_subject(t(key, event: event_title(event)))]
      end

      deliver(to: order.buyer_email, subject: subject, html: html, tag: "order_confirmation", delivery: delivery,
        attachments: pdfs.attachments, order_id: order.id)
    end

    def send_order_recovery(order, delivery: nil)
      return nil if order.nil? || order.roster_generic_recovery_blocked?
      return send_prepared_direct(delivery) if configured? && !delivery&.preparing_outbound_payload

      html, subject = in_locale(order.locale) do
        [build_order_recovery_html(order), safe_subject(t("order_recovery.subject", reference: order.reference))]
      end
      deliver(
        to: order.buyer_email,
        subject: subject,
        html: html,
        tag: "order_recovery",
        delivery: delivery, order_id: order.id
      )
    end

    def send_order_recovery_list(order_ids_or_orders, recipient:, delivery: nil, truncated: false)
      return send_prepared_direct(delivery) if configured? && !delivery&.preparing_outbound_payload

      normalized_recipient = recipient.to_s.strip.downcase
      ids = if order_ids_or_orders.first.is_a?(Order)
        order_ids_or_orders.map(&:id).compact.uniq
      else
        Array(order_ids_or_orders).map(&:to_i).select(&:positive?).uniq
      end
      return if ids.empty?

      # Plain read with no order row locks: MessageDeliveryJob holds the delivery
      # row lock while rendering, whereas DataRetention locks order -> delivery.
      # OrderRecoveryRequestJob already issued/extended guest access under the
      # order lock, so rendering only builds signed links from current order state;
      # a concurrent revocation simply makes the emailed link invalid (fails closed).
      by_id = Order.where(id: ids, user_id: nil)
        .where("LOWER(BTRIM(buyer_email)) = ?", normalized_recipient)
        .preload(:event)
        .index_by(&:id)
      orders = ids.filter_map { |id| by_id[id] }.reject(&:roster_generic_recovery_blocked?)
      return if orders.empty?
      return send_order_recovery(orders.first, delivery: delivery) if orders.size == 1 && !truncated

      html, subject = in_locale(shared_order_locale(orders)) do
        subject = if orders.size == 1
          t("order_recovery.subject", reference: orders.first.reference)
        else
          t("order_recovery.list_subject", count: orders.size)
        end
        [build_order_recovery_list_html(orders, truncated: truncated), safe_subject(subject)]
      end
      deliver(
        to: normalized_recipient,
        subject: subject,
        html: html,
        tag: "order_recovery",
        delivery: delivery,
        order_id: orders.first.id
      )
    end

    def send_event_change_notification(change, order, delivery: nil)
      return unless change && EventChange::TYPES.include?(change.change_type)

      # A transferred ticket's holder has no order link or refund choice, and
      # their language is unknown, so English.
      holder = delivery&.metadata.to_h["audience"] == "holder"
      recipient = delivery&.recipient.presence || order.buyer_email
      html, subject = in_locale(holder ? AppLocale::DEFAULT : order.locale) do
        if change.change_type == "cancelled"
          build_event_cancelled_html(change, order, holder: holder, delivery: delivery)
        else
          build_event_change_html(change, order, holder: holder, delivery: delivery)
        end
      end
      deliver(to: recipient, subject: subject, html: html, tag: "event_change", delivery: delivery, order_id: order.id)
    end

    def send_pass_event_change_notification(change, order, delivery: nil)
      return unless change && EventChange::TYPES.include?(change.change_type)

      # A pass holder/attendee distinct from the buyer never receives the buyer's
      # order access URL or guest token, and their language is unknown, so English.
      holder = delivery&.metadata.to_h["audience"] == "pass_holder"
      recipient = holder ? delivery.recipient : (delivery&.recipient.presence || order.buyer_email)
      html, subject = in_locale(holder ? AppLocale::DEFAULT : order.locale) do
        if change.change_type == "cancelled"
          build_pass_event_cancelled_html(change, order, holder: holder, delivery: delivery)
        else
          build_pass_event_change_html(change, order, holder: holder, delivery: delivery)
        end
      end
      deliver(to: recipient, subject: subject, html: html, tag: "pass_event_change", delivery: delivery, order_id: order.id)
    end

    def send_age_restriction_notice(change, order, delivery: nil, pass: false)
      return unless change&.change_type == "age_restriction_changed"

      rules = change.after_data.to_h["rules"]
      return unless rules.is_a?(Array) && rules.any?

      event = change.event
      title = event_title(event)
      min_age = rules.map { |r| r["min_age"].to_i }.max
      age_label = min_age >= 21 ? "21+" : "18+"

      holder = delivery&.metadata.to_h["audience"]&.end_with?("_holder", "holder")
      recipient = delivery&.recipient.presence || order.buyer_email
      tag = pass ? "pass_age_restriction_notice" : "age_restriction_notice"

      html, subject = in_locale(holder ? AppLocale::DEFAULT : order.locale) do
        link = holder ? "#{frontend_url}/my-tickets" : order_access_url(order, delivery: delivery)
        cta = holder ? "View my tickets" : "View your order"
        heading = "Age requirement updated for #{title}"

        body = email_wrapper(heading) do
          <<~HTML
            <h2 style="color: #1f2937; margin: 0 0 8px; font-size: 22px;">#{h(heading)}</h2>
            <p style="color: #374151; margin: 0 0 16px;">The age requirement for your #{pass ? 'pass night' : 'event'} has been updated to <strong>#{h(age_label)} &middot; photo ID required</strong>.</p>
            <p style="color: #374151; margin: 0 0 16px;">Please bring a valid photo ID showing you meet the #{h(age_label)} age requirement. Attendees who cannot present a qualifying ID at the door may be turned away.</p>
            <a href="#{h(link)}" style="display: inline-block; background: #0e7c7b; color: white; text-decoration: none; padding: 14px 28px; border-radius: 10px; font-weight: 600;">#{cta}</a>
          HTML
        end
        [body, safe_subject("Age requirement updated — #{title}")]
      end
      deliver(to: recipient, subject: subject, html: html, tag: tag, delivery: delivery, order_id: order.id)
    end

    def send_event_update(delivery)
      update = EventUpdate.find(delivery.metadata.fetch("event_update_id"))
      # Only the envelope follows the buyer's language. The organizer's message
      # is sent exactly as written, never translated.
      in_locale(buyer_order_locale(delivery.order, delivery.recipient)) do
        subject = safe_subject(t("event_update.subject", event: event_title(update.event)))
        html = email_wrapper(subject) do
          <<~HTML
            <h2>#{h(subject)}</h2>
            <p>#{ht("event_update.from", organizer: update.organizer_name)}</p>
            <p lang="#{AppLocale::DEFAULT}">#{h(update.body).gsub("\n", "<br>")}</p>
            <p><a href="#{h(PublicSiteUrl.event(update.event))}">#{ht("event_update.view_event")}</a></p>
          HTML
        end
        deliver(to: delivery.recipient, subject: subject, html: html, tag: "event_update", delivery: delivery)
      end
    end

    # ── Individual Ticket Email ─────────────────────────────────────
    def send_ticket_email(ticket, delivery: nil)
      recipient = delivery&.recipient.presence || ticket&.attendee_email
      return nil if recipient.blank? || MessageDelivery.placeholder_email?(recipient) || ticket&.order&.roster_confirmation_held?
      return send_prepared_direct(delivery) if configured? && !delivery&.preparing_outbound_payload

      event = ticket.event
      ticket_type = ticket.ticket_type
      pdfs = TicketEmailAttachments.plan([ticket])
      html, subject = in_locale(ticket.order&.locale) do
        [build_ticket_email_html(ticket, event, ticket_type, pdfs: pdfs),
          safe_subject(t("ticket.subject", event: event_title(event)))]
      end

      deliver(to: ticket.attendee_email, subject: subject, html: html, tag: "ticket_delivery", delivery: delivery,
        attachments: pdfs.attachments, ticket_id: ticket.id)
    end

    # ── Refund Notification ─────────────────────────────────────────
    def send_refund_notification(order, delivery: nil)
      return send_prepared_direct(delivery) if configured? && !delivery&.preparing_outbound_payload

      event = order.event
      # The order's cumulative total may have changed while this email waited.
      # Never guess which refund a legacy or malformed delivery describes.
      unless delivery&.metadata&.key?("refund_id")
        raise MessageWirePayload::Unavailable, "Refund notification requires its specific refund"
      end

      refund = order.refunds.succeeded.find(delivery.metadata.fetch("refund_id"))
      night = pass_night_event(refund)
      html, subject = in_locale(order.locale) do
        key = if night
          "refund.pass_night_subject"
        elsif refund.reason == Commerce::LateCaptureRefund::REASON
          "refund.late_capture_subject"
        elsif event.cancelled? && refund.provider == "stripe"
          "refund.cancelled_subject"
        else
          "refund.subject"
        end
        [build_refund_notification_html(order, event, refund: refund),
          safe_subject(t(key, event: event_title(night || event), amount: money(refund.amount_cents)))]
      end

      deliver(to: order.buyer_email, subject: subject, html: html, tag: "refund_notification", delivery: delivery,
        order_id: order.id)
    end

    # ── Waitlist Notification ──────────────────────────────────────
    def send_waitlist_notification(waitlist_entry, delivery: nil)
      return unless waitlist_entry.email.present?

      event = waitlist_entry.event
      event_url = "#{frontend_url}/events/#{event.slug}"
      details = nil
      html, subject = in_locale(waitlist_entry.locale) do
        details = commercial_details(delivery)
        [build_waitlist_notification_html(waitlist_entry, event, event_url, details[:footer]),
          safe_subject(t("waitlist.subject", event: event_title(event)))]
      end

      deliver(to: waitlist_entry.email, subject: subject, html: html, tag: "waitlist_notification", delivery: delivery,
        entry_id: waitlist_entry.id, unsubscribe_url: details[:one_click_url], sender_name: details[:organizer_name])
    end

    def send_ticket_transfer(transfer, delivery: nil)
      return send_prepared_direct(delivery) if configured? && !delivery&.preparing_outbound_payload

      url = "#{frontend_url}/ticket-transfers/accept?token=#{ERB::Util.url_encode(TicketTransferCredential.issue(transfer))}"
      event = transfer.ticket.event
      # The recipient may speak a different language from the sender.
      html, subject = in_locale(transfer.locale) do
        english_help = if I18n.locale != :en
          I18n.with_locale(:en) do
            %(<p lang="en"><a href="#{url}">#{ht('transfer.accept')}</a> · #{ht('transfer.sign_in',
              email: transfer.recipient_email, expires_at: format_local_datetime(transfer.expires_at, event.timezone))}</p>)
          end
        end
        age_notice = age_disclosure_lines_html(
          AgeRestrictions::Presenter.for_ticket(transfer.ticket, locale: I18n.locale, include_order_evidence: false)
        )
        body = email_wrapper(t("transfer.title")) do
          <<~HTML
            <h2 style="color:#1f2937">#{ht('transfer.heading')}</h2>
            <p style="color:#6b7280">#{h(event_title(event))} — #{h(ticket_type_name(transfer.ticket.ticket_type))}</p>
            #{age_notice}
            <p><a href="#{url}" style="display:inline-block;background:#0e7c7b;color:white;padding:14px 28px;border-radius:10px;text-decoration:none">#{ht('transfer.accept')}</a></p>
            <p style="color:#6b7280;font-size:14px">#{ht('transfer.sign_in', email: transfer.recipient_email,
              expires_at: format_local_datetime(transfer.expires_at, event.timezone))}</p>
            #{english_help}
          HTML
        end
        [body, safe_subject(t("transfer.subject", event: event_title(event)))]
      end
      deliver(to: transfer.recipient_email, subject: subject,
        html: html, tag: "ticket_transfer", delivery: delivery, ticket_id: transfer.ticket_id)
    end

    def send_waiver_sign_link(link, delivery: nil)
      return send_prepared_direct(delivery) if configured? && !delivery&.preparing_outbound_payload

      url = link.signing_url
      event = link.event
      ticket = link.ticket
      code = "HP-T#{ticket.id}"
      participant = link.participant_name.presence || ticket.attendee_name.presence
      html, subject = in_locale(link.locale) do
        intro = if participant.present?
          ht("waiver_sign_link.participant_intro", participant: participant,
            ticket_type: ticket_type_name(ticket.ticket_type), code: code, event: event_title(event))
        else
          ht("waiver_sign_link.intro",
            ticket_type: ticket_type_name(ticket.ticket_type), code: code, event: event_title(event))
        end
        body = email_wrapper(t("waiver_sign_link.title")) do
          <<~HTML
            <h2 style="color:#1f2937">#{ht('waiver_sign_link.heading')}</h2>
            <p style="color:#4b5563">#{intro}</p>
            <p><a href="#{h(url)}" style="display:inline-block;background:#0e7c7b;color:white;padding:14px 28px;border-radius:10px;text-decoration:none">#{ht('waiver_sign_link.cta')}</a></p>
            <p style="color:#6b7280;font-size:14px">#{ht('waiver_sign_link.no_account')}</p>
            <p style="color:#6b7280;font-size:14px">#{ht('waiver_sign_link.expires', expires_at: format_local_datetime(link.expires_at, event.timezone))}</p>
          HTML
        end
        [body, safe_subject(t("waiver_sign_link.subject", event: event_title(event)))]
      end
      deliver(to: link.recipient_email, subject: subject,
        html: html, tag: "waiver_sign_link", delivery: delivery, ticket_id: link.ticket_id)
    end

    def send_waiver_reminder(link, milestone: "reminder_72h", delivery: nil)
      return send_prepared_direct(delivery) if configured? && !delivery&.preparing_outbound_payload

      url = link.signing_url
      event = link.event
      ticket = link.ticket
      code = "HP-T#{ticket.id}"
      is_24h = milestone.to_s == "reminder_24h"
      html, subject = in_locale(link.locale) do
        subject_key = is_24h ? "waiver_reminder.subject_24h" : "waiver_reminder.subject_72h"
        body_key = is_24h ? "waiver_reminder.body_24h" : "waiver_reminder.body_72h"
        body = email_wrapper(t("waiver_reminder.title")) do
          <<~HTML
            <h2 style="color:#1f2937">#{ht('waiver_reminder.heading')}</h2>
            <p style="color:#4b5563">#{ht(body_key, event: event_title(event),
              starts_at: format_event_date(event) || '', ticket_type: ticket_type_name(ticket.ticket_type), code: code)}</p>
            <p><a href="#{h(url)}" style="display:inline-block;background:#0e7c7b;color:white;padding:14px 28px;border-radius:10px;text-decoration:none">#{ht('waiver_reminder.cta')}</a></p>
            <p style="color:#6b7280;font-size:14px">#{ht('waiver_reminder.no_account')}</p>
          HTML
        end
        [body, safe_subject(t(subject_key, event: event_title(event)))]
      end
      deliver(to: link.recipient_email, subject: subject,
        html: html, tag: "waiver_reminder", delivery: delivery, ticket_id: link.ticket_id)
    end

    def send_waitlist_offer(offer, delivery: nil)
      return send_prepared_direct(delivery) if configured? && !delivery&.preparing_outbound_payload

      url = "#{frontend_url}/events/#{offer.event.slug}?waitlist_offer=#{ERB::Util.url_encode(WaitlistCredential.offer(offer))}"
      event = offer.event
      details = nil
      html, subject = in_locale(offer.waitlist_entry.locale) do
        details = commercial_details(delivery)
        body = email_wrapper(t("waitlist_offer.title")) do
          <<~HTML
            <h2 style="color:#1f2937">#{ht('waitlist_offer.heading')}</h2>
            <p style="color:#6b7280">#{ht('waitlist_offer.body', count: offer.quantity,
              ticket_type: ticket_type_name(offer.ticket_type), event: event_title(event))}</p>
            <p><a href="#{url}" style="display:inline-block;background:#0e7c7b;color:white;padding:14px 28px;border-radius:10px;text-decoration:none">#{ht('waitlist_offer.cta')}</a></p>
            <p style="color:#6b7280;font-size:14px">#{ht('waitlist_offer.expires',
              expires_at: format_local_datetime(offer.expires_at, event.timezone))}</p>
            #{details[:footer]}
          HTML
        end
        [body, safe_subject(t("waitlist_offer.subject", event: event_title(event)))]
      end
      deliver(to: offer.waitlist_entry.email, subject: subject,
        html: html, tag: "waitlist_offer", delivery: delivery, offer_id: offer.id,
        unsubscribe_url: details[:one_click_url], sender_name: details[:organizer_name])
    end

    def send_audience_mailing(delivery)
      mailing = delivery.audience_mailing
      token = if mailing.organization
        MarketingUnsubscribe.token(organization: mailing.organization, email: delivery.recipient)
      else
        EmailPreferences.token(delivery.recipient, scope: "platform_unsubscribe")
      end
      api = PublicSiteUrl.api || "http://localhost:3000"
      one_click = mailing.organization ? "#{api}/api/v1/marketing/unsubscribe/#{ERB::Util.url_encode(token)}" :
        "#{api}/api/v1/platform_subscriptions/unsubscribe/#{ERB::Util.url_encode(token)}"
      visible = mailing.organization ? "#{frontend_url}/unsubscribe/#{ERB::Util.url_encode(token)}" :
        "#{frontend_url}/email-preferences/#{ERB::Util.url_encode(EmailPreferences.token(delivery.recipient))}"
      html = in_locale(AppLocale::DEFAULT) do
        email_wrapper(delivery.metadata.fetch("subject")) do
          %(<h2>#{h(delivery.metadata.fetch('subject'))}</h2><div style="white-space:pre-wrap">#{h(delivery.metadata.fetch('body'))}</div><p>#{ht("alerts.sender", name: delivery.metadata.fetch("organizer_name"))}</p><p>#{h(delivery.metadata.fetch('mailing_address'))}</p><p><a href="#{h(visible)}">#{ht("alerts.unsubscribe")}</a> · <a href="#{h(EmailPreferences.url(delivery.recipient))}">#{ht("alerts.preferences")}</a></p>)
        end
      end
      deliver(to: delivery.recipient, subject: delivery.metadata.fetch("subject"), html: html, delivery: delivery,
        tag: delivery.template, unsubscribe_url: one_click, sender_name: delivery.metadata.fetch("organizer_name"))
    end

    def send_communication_campaign(delivery)
      return send_prepared_direct(delivery) if configured? && !delivery&.preparing_outbound_payload

      organization = delivery.event.organization
      token = MarketingUnsubscribe.token(organization: organization, email: delivery.recipient)
      unsubscribe_url = "#{frontend_url}/unsubscribe/#{ERB::Util.url_encode(token)}"
      one_click_url = "#{PublicSiteUrl.api || 'http://localhost:3000'}/api/v1/marketing/unsubscribe/#{ERB::Util.url_encode(token)}"
      html = email_wrapper(delivery.metadata.fetch("subject")) do
        <<~HTML
          <h2 style="color:#1f2937">#{h(delivery.metadata.fetch('subject'))}</h2>
          <div style="color:#4b5563;white-space:pre-wrap">#{h(delivery.metadata.fetch('body'))}</div>
          <p style="color:#6b7280;font-size:13px">Sent by #{h(delivery.metadata.fetch('organizer_name'))} through HåfaPass.</p>
          <p style="color:#6b7280;font-size:13px">#{h(delivery.metadata.fetch('mailing_address'))}</p>
          <p><a href="#{h(EmailPreferences.url(delivery.recipient))}">Email preferences</a></p>
          <p><a href="#{h(unsubscribe_url)}">Unsubscribe from #{h(delivery.metadata.fetch('organizer_name'))} emails</a></p>
        HTML
      end
      deliver(to: delivery.recipient, subject: safe_subject(delivery.metadata.fetch("subject")), html: html,
        tag: "communication_campaign", delivery: delivery, campaign_id: delivery.communication_campaign_id,
        unsubscribe_url: one_click_url, sender_name: delivery.metadata.fetch("organizer_name"))
    end

    def send_event_reminder(reminder, delivery: nil)
      event = reminder.event
      order = reminder.user.orders.where(event: event, status: [:completed, :partially_refunded, :refunded])
        .order(created_at: :desc).first
      url = if event.publicly_visible?
        "#{frontend_url}/events/#{ERB::Util.url_encode(event.slug)}"
      elsif order
        order_access_url(order, delivery: delivery)
      end
      # Reminders belong to an account, which has no saved language; the
      # account's own latest order for this event is the buyer's recorded one.
      html, subject = in_locale(order&.locale) do
        venue_line = [event.venue_name, format_event_date(event)].compact_blank.join(" · ")
        cta = order && !event.publicly_visible? ? ht("event_reminder.view_order") : ht("event_reminder.view_event")
        body = email_wrapper(t("event_reminder.title")) do
          <<~HTML
            <h2 style="color:#1f2937">#{ht('event_reminder.heading', event: event_title(event))}</h2>
            <p style="color:#6b7280">#{h(venue_line)}</p>
            #{url ? %(<p><a href="#{h(url)}" style="display:inline-block;background:#0e7c7b;color:white;padding:14px 28px;border-radius:10px;text-decoration:none">#{cta}</a></p>) : "<p>#{ht('event_reminder.no_link')}</p>"}
            #{event_venue_directions_html(event, include_address: true)}
          HTML
        end
        [body, safe_subject(t("event_reminder.subject", event: event_title(event)))]
      end
      deliver(to: reminder.user.email, subject: subject, html: html,
        tag: "event_reminder", delivery: delivery, reminder_id: reminder.id)
    end

    def send_ticket_reminder(order, event: nil, delivery: nil)
      target_event = event || delivery&.event || order&.event
      return nil if order.nil? || target_event.nil?
      return nil if MessageDelivery.placeholder_email?(order.buyer_email)
      if order.roster_order?
        return nil if order.roster_no_email? || order.roster_confirmation_held? ||
          !TicketReminders::Eligibility.roster_confirmation_sent?(
            order.roster_participant_ticket,
            buyer_email: order.buyer_email
          )
        return nil if !delivery&.preparing_outbound_payload && !RosterImports::Config.mail_release_enabled?
      end
      return send_prepared_direct(delivery) if configured? && !delivery&.preparing_outbound_payload

      site_settings = SiteSetting.select(:payment_mode, :platform_name).first
      payment_mode = site_settings&.payment_mode || "simulate"
      platform_name = site_settings&.platform_name.presence || "HåfaPass"

      tickets = TicketReminders::Eligibility.eligible_tickets(order, event: target_event, payment_mode: payment_mode)
      return nil if tickets.empty?

      html, subject = in_locale(order.locale) do
        [build_ticket_reminder_html(order, target_event, tickets, delivery: delivery, platform_name: platform_name),
          safe_subject(t("ticket_reminder.subject", event: event_title(target_event)))]
      end

      deliver(
        to: order.buyer_email,
        subject: subject,
        html: html,
        tag: TicketReminders::Eligibility::TEMPLATE,
        delivery: delivery,
        order_id: order.id
      )
    end

    # Organizer-run package slice: no claim link or token, only the deadline and
    # the organizer to contact.
    def send_sponsor_deadline_reminder(delivery)
      return send_prepared_direct(delivery) if configured? && !delivery.preparing_outbound_payload

      package = delivery.sponsor_package
      organization = package.organization
      event = delivery.event
      deadline = Time.iso8601(delivery.metadata.fetch("claim_deadline_at"))
      scope = package.event_series&.name || event&.title
      greeting = package.sponsor.contact_name.presence || package.sponsor.name
      html, subject = in_locale(AppLocale::DEFAULT) do
        deadline_text = format_local_datetime(deadline, event&.timezone)
        body = email_wrapper("Sponsor ticket deadline") do
          <<~HTML
            <h2 style="color:#1f2937">Your sponsor ticket deadline is tomorrow</h2>
            <p style="color:#4b5563">Hi #{h(greeting)},</p>
            <p style="color:#4b5563">#{h(organization.name)} needs the guest names for #{h(package.name)} (#{h(scope)}) by #{h(deadline_text)}.</p>
            <p style="color:#4b5563">Send any remaining names to #{h(organization.name)} before then. Guests already named keep their tickets. Tickets without a name return to general sale at the deadline.</p>
          HTML
        end
        [body, safe_subject("Reminder: #{package.name} guest names are due #{deadline_text}")]
      end
      deliver(to: delivery.recipient, subject: subject, html: html, tag: Sponsors::DeadlineReminders::TEMPLATE,
        delivery: delivery, sender_name: organization.name)
    end

    def send_organization_invitation(membership, delivery: nil)
      return send_prepared_direct(delivery) if configured? && !delivery&.preparing_outbound_payload

      organization = membership.organization
      events = organization.events.where(id: membership.pending_event_ids).order(:starts_at)
      role = OrganizationRoles.label(membership.role)
      event_line = if events.any?
        "<p style=\"color:#4b5563\">You'll work at: #{events.map { |event| h(event.title) }.join(', ')}.</p>"
      else
        ""
      end
      html = email_wrapper("Team invitation") do
        <<~HTML
          <h2 style="color:#1f2937">Join #{h(organization.name)} on HåfaPass</h2>
          <p style="color:#4b5563">#{h(inviter_name(membership.invited_by_user))} invited you as <strong>#{h(role)}</strong>: #{h(OrganizationRoles.description(membership.role))}.</p>
          #{event_line}
          <p><a href="#{OrganizationInvitation.accept_url(membership)}" style="display:inline-block;background:#0e7c7b;color:white;padding:14px 28px;border-radius:10px;text-decoration:none">Accept invitation</a></p>
          <p style="color:#6b7280;font-size:14px">Sign in or create an account using #{h(membership.invited_email)}. This link expires #{h(format_invitation_expiry(membership.invitation_expires_at))}.</p>
        HTML
      end
      deliver(to: membership.invited_email, subject: safe_subject("You're invited to #{organization.name} on HåfaPass"),
        html: html, tag: "organization_invitation", delivery: delivery, membership_id: membership.id)
    end

    def send_platform_invitation(invitation, delivery: nil)
      return send_prepared_direct(delivery) if configured? && !delivery&.preparing_outbound_payload

      role = OrganizationRoles.platform_label(invitation.role)
      url = "#{frontend_url}/platform-invitations/accept?token=#{ERB::Util.url_encode(PlatformInvitations.token_for(invitation))}"
      html = email_wrapper("HåfaPass staff invitation") do
        <<~HTML
          <h2 style="color:#1f2937">Join the HåfaPass team</h2>
          <p style="color:#4b5563">#{h(inviter_name(invitation.invited_by_user))} invited you as <strong>#{h(role)}</strong>: #{h(OrganizationRoles.platform_description(invitation.role))}.</p>
          <p><a href="#{url}" style="display:inline-block;background:#0e7c7b;color:white;padding:14px 28px;border-radius:10px;text-decoration:none">Accept invitation</a></p>
          <p style="color:#6b7280;font-size:14px">Sign in or create an account using #{h(invitation.email)}. Your access starts once that email is verified. This link expires #{h(format_invitation_expiry(invitation.expires_at))}.</p>
        HTML
      end
      deliver(to: invitation.email, subject: safe_subject("You're invited to the HåfaPass team"),
        html: html, tag: "platform_invitation", delivery: delivery, invitation_id: invitation.id)
    end

    # ── Guest List Notification ─────────────────────────────────────
    def send_guest_list_notification(guest_entry, delivery: nil)
      return unless guest_entry.guest_email.present?

      event = guest_entry.event
      # Organizer staff add guest-list entries; the guest never chose a
      # language, so these stay English like other staff-created orders.
      html, subject = in_locale(AppLocale::DEFAULT) do
        [build_guest_list_html(guest_entry, event), safe_subject(t("guest_list.subject", event: event_title(event)))]
      end

      deliver(to: guest_entry.guest_email, subject: subject, html: html, tag: "guest_list", delivery: delivery,
        entry_id: guest_entry.id)
    end

    private

    def commercial_metadata(event)
      organization = event.organization
      { mailing_address: organization.marketing_mailing_address, organizer_name: organization.name }
    end

    def commercial_details(delivery)
      raise MessageWirePayload::Unavailable, "Commercial email requires a durable delivery" unless delivery

      organization = delivery.event.organization
      entry = if delivery.template == "waitlist_offer"
        WaitlistOffer.find(delivery.metadata.fetch("waitlist_offer_id")).waitlist_entry
      else
        WaitlistEntry.find(delivery.metadata.fetch("waitlist_entry_id"))
      end
      encoded_token = ERB::Util.url_encode(WaitlistUnsubscribe.token(entry))
      name = delivery.metadata.fetch("organizer_name")
      address = delivery.metadata.fetch("mailing_address")
      footer = <<~HTML
        <p style="color:#6b7280;font-size:13px">#{ht('alerts.sender', name: name)}</p>
        <p style="color:#6b7280;font-size:13px">#{h(address)}</p>
        <p><a href="#{h("#{frontend_url}/unsubscribe/#{encoded_token}")}">#{ht('alerts.stop_event')}</a> · <a href="#{h(EmailPreferences.url(delivery.recipient))}">#{ht('alerts.preferences')}</a></p>
      HTML
      { footer: footer, organizer_name: name,
        one_click_url: "#{PublicSiteUrl.api || 'http://localhost:3000'}/api/v1/marketing/unsubscribe/#{encoded_token}" }
    end

    def create_delivery(order: nil, ticket: nil, event: nil, requested_by: nil, template:, recipient:, metadata: {},
      idempotency_key: nil, organization_membership: nil, platform_invitation: nil, privacy_request: nil,
      sponsor_package: nil)
      digest_source = [template, recipient.to_s.downcase, order&.cache_key_with_version,
        ticket&.cache_key_with_version, event&.cache_key_with_version, metadata.to_json].join("|")
      invitation_subject = organization_membership || platform_invitation
      digest_source = "#{digest_source}|#{invitation_subject.class.name}/#{invitation_subject.id}" if invitation_subject
      digest_source = "#{digest_source}|SponsorPackage/#{sponsor_package.id}" if sponsor_package
      suppressed = recipient.to_s.strip.downcase.end_with?("@boxoffice.local") ||
        (template != "privacy_request_confirmation" && PrivacyEmailSuppression.for?(recipient))
      now = Time.current if suppressed
      attributes = {
        order: order,
        ticket: ticket,
        event: event,
        organization_membership: organization_membership,
        platform_invitation: platform_invitation,
        privacy_request: privacy_request,
        sponsor_package: sponsor_package,
        requested_by: requested_by,
        channel: "email",
        template: template,
        recipient: suppressed ? "deleted@privacy.invalid" : recipient.to_s.strip.downcase,
        provider: delivery_provider,
        payload_digest: Digest::SHA256.hexdigest(digest_source),
        metadata: suppressed ? {} : metadata,
        status: suppressed ? :suppressed : :queued,
        suppressed_at: now,
        content_finalized_at: now
      }
      return MessageDelivery.create!(attributes) unless idempotency_key

      MessageDelivery.find_or_create_by!(idempotency_key: idempotency_key) do |delivery|
        delivery.assign_attributes(attributes)
      end
    end

    def record_enqueue_failure(delivery, error)
      delivery&.update(status: :failed, last_error: "#{error.class}: #{error.message}")
    rescue StandardError => tracking_error
      Rails.logger.error("[MessageDelivery] Unable to record enqueue failure: #{tracking_error.class}")
    end

    def delivery_provider
      return "resend" if configured?
      return "disabled" if Rails.env.production?

      "simulated"
    end

    # ── Unified delivery method ─────────────────────────────────────
    def deliver(to:, subject:, html:, tag: nil, delivery: nil, attachments: nil, **log_meta)
      recipient = delivery ? delivery.recipient : to
      return if recipient.blank? || MessageDelivery.placeholder_email?(recipient)

      sender_name = log_meta[:sender_name].to_s.gsub(/[\r\n<>"\\]/, " ").squish.first(80)
      from = sender_name.present? ? %("#{sender_name} via HåfaPass" <#{from_email}>) : from_email
      params = { from: from, to: recipient, subject: subject, html: html }
      # Ticket PDFs travel as provider-fetched URLs (see TicketEmailAttachments).
      params[:attachments] = attachments if attachments.present?
      params[:reply_to] = ENV["MAILER_REPLY_TO"].to_s.strip.presence || SiteSetting::DEFAULT_SUPPORT_EMAIL
      params[:subject] = "[HåfaPass TEST] #{subject}" if ProviderRehearsal.enabled?
      params[:tags] = [{ name: "application", value: "hafapass" }]
      params[:tags] << { name: "category", value: tag } if tag.present?
      if log_meta[:unsubscribe_url]
        params[:headers] = { "List-Unsubscribe" => "<#{log_meta[:unsubscribe_url]}>",
          "List-Unsubscribe-Post" => "List-Unsubscribe=One-Click" }
      end
      return params.deep_stringify_keys if delivery&.preparing_outbound_payload

      deliver_payload(params, delivery: delivery)
    end

    def deliver_payload(params, delivery: nil)
      unless configured?
        if Rails.env.production? || (delivery&.provider == "resend" && delivery.prepared_request?)
          raise ProviderDisabled, "Production email is disabled until current Resend evidence is approved"
        end
        Rails.logger.info("[EmailService SIMULATE] delivery=#{delivery&.id} template=#{delivery&.template}")
        return { simulated: true }
      end

      raise MessageWirePayload::Unavailable, "Real email requires a durable MessageDelivery attempt" unless delivery

      dispatch_prepared_delivery(delivery)
    end

    # Unified pre-transport verification for both MessageDeliveryJob and direct
    # EmailService dispatch. Runs the shared short campaign authorization
    # boundary when applicable, verifies live gates and exact active lease
    # ownership under canonical locks, validates frozen wire bytes and staging
    # recipients outside locks, then rechecks persisted lease/owner/terminal
    # state at the final boundary and caps the provider deadline by remaining lease.
    def dispatch_prepared_delivery(delivery)
      unless delivery.persisted? && !delivery.has_changes_to_save?
        raise MessageWirePayload::Unavailable, "A durable active send attempt is required"
      end

      delivery.dispatch_provider_io_started = false
      expected_lease_token = delivery.send_lease_token
      caller_previously_unknown = delivery.dispatch_previously_unknown
      caller_expected_attempts = delivery.dispatch_expected_attempts

      if delivery.template == "communication_campaign" && delivery.provider == "resend" && configured?
        if expected_lease_token.blank?
          raise MessageWirePayload::Unavailable, "A durable active send attempt is required"
        end

        auth = MessageDeliveryJob.authorize_campaign_dispatch!(
          delivery,
          lease_token: expected_lease_token,
          previously_unknown: caller_previously_unknown,
          expected_attempts: caller_expected_attempts
        )
        if auth == :authorization_cancelled
          WaitlistDelivery.reconcile_failure!(delivery)
          MessageProviderEventProcessor.reconcile_for!(delivery)
          raise DispatchBlocked, CommunicationCampaign::DELIVERY_AUTHORIZATION_ERROR
        end
      end

      prepared = WaitlistLocks.for_delivery(delivery) do
        if delivery.provider == "simulated"
          raise ProviderDisabled, "Production email cannot simulate a delivery" if Rails.env.production?

          next :simulated
        end
        unless delivery.provider == "resend" && configured?
          raise ProviderDisabled, "The prepared email provider is unavailable"
        end
        if delivery.content_replay_blocked?
          raise MessageWirePayload::Unavailable,
            "Prepared email content cannot be replayed after #{delivery.content_replay_block_reason}"
        end
        if MessageDeliveryJob.terminal?(delivery)
          raise MessageWirePayload::Unavailable, "Delivery is already in a terminal state"
        end
        verify_transport_context!(delivery)
        unless delivery.attempts.positive? && delivery.provider_attempted_at.present? &&
            delivery.provider_outcome_unknown? &&
            expected_lease_token.present? &&
            delivery.send_lease_token == expected_lease_token &&
            delivery.active_send_lease? &&
            (caller_expected_attempts.nil? || delivery.attempts == caller_expected_attempts)
          raise MessageWirePayload::Unavailable, "A durable active send attempt is required"
        end
        if delivery.provider_replay_expired?
          raise MessageDeliveryJob::ReplayExpired, "Provider result requires reconciliation before replay"
        end

        effective_previously_unknown = caller_previously_unknown.nil? ?
          delivery.unconfirmed_provider_result? : (caller_previously_unknown == true)

        if delivery.undeliverable_recipient?
          MessageDeliveryJob.apply_blocked_dispatch!(
            delivery,
            { status: :cancelled, reason: "Recipient address is a reserved placeholder" },
            previously_unknown: effective_previously_unknown,
            clear_lease: true
          )
          next { blocked_reason: "Recipient address is a reserved placeholder" }
        end

        if (blocked = MessageDeliveryJob.evaluate_live_dispatch_gate(delivery))
          MessageDeliveryJob.apply_blocked_dispatch!(
            delivery,
            blocked,
            previously_unknown: effective_previously_unknown,
            clear_lease: true
          )
          next { blocked_reason: blocked[:reason] }
        end

        { idempotency_key: delivery.idempotency_key }
      end
      return { simulated: true } if prepared == :simulated
      if prepared[:blocked_reason].present?
        WaitlistDelivery.reconcile_failure!(delivery)
        MessageProviderEventProcessor.reconcile_for!(delivery)
        raise DispatchBlocked, prepared[:blocked_reason]
      end

      sdk_payload = MessageWirePayload.for_delivery(delivery)
      if Rails.env.staging? && !ProviderRehearsal.email_payload_allowed?(sdk_payload)
        raise ProviderDisabled, "Staging email is restricted to approved rehearsal recipients"
      end

      provider_deadline = verify_transport_lease_fence!(
        delivery,
        expected_lease_token: expected_lease_token,
        expected_attempts: caller_expected_attempts,
        max_deadline: MessageDeliveryJob::PROVIDER_TIMEOUT
      )

      delivery.dispatch_provider_io_started = true
      Timeout.timeout(provider_deadline) do
        send_resend_email(sdk_payload, idempotency_key: prepared.fetch(:idempotency_key))
      end
    end

    def send_resend_email(payload, idempotency_key:)
      Resend::Emails.send(payload, options: { idempotency_key: idempotency_key })
    rescue NoMethodError => error
      raise unless error.name == :transform_keys! && !error.receiver.is_a?(Hash)

      raise MessageDeliveryJob::UnknownProviderResult,
        "Provider returned unexpected JSON response shape (#{error.receiver.class})"
    end
    private :send_resend_email

    def verify_transport_lease_fence!(delivery, expected_lease_token:, expected_attempts:, max_deadline:,
      check_privacy_redacted: false)
      delivery.with_lock do
        if delivery.content_replay_blocked?
          raise MessageWirePayload::Unavailable,
            "Prepared email content cannot be replayed after #{delivery.content_replay_block_reason}"
        end
        if check_privacy_redacted && (delivery.privacy_redacted? || delivery.undeliverable_recipient?)
          raise MessageWirePayload::Unavailable,
            "Prepared email content cannot be replayed after privacy_redacted"
        end
        if MessageDeliveryJob.terminal?(delivery)
          raise MessageWirePayload::Unavailable, "Delivery is already in a terminal state"
        end
        unless expected_lease_token.present? &&
            delivery.send_lease_token == expected_lease_token &&
            (expected_attempts.nil? || delivery.attempts == expected_attempts)
          raise MessageDeliveryJob::UnknownProviderResult,
            "Provider request lease changed; reconcile acceptance before replay"
        end

        yield if block_given?

        remaining_lease = delivery.send_lease_expires_at ? (delivery.send_lease_expires_at - Time.current) : 0.0
        unless remaining_lease.positive?
          raise MessageDeliveryJob::UnknownProviderResult, "Provider request lease expired before transport"
        end

        [max_deadline.to_f, remaining_lease.to_f].min
      end
    end
    private :verify_transport_lease_fence!

    def send_prepared_direct(delivery)
      raise MessageWirePayload::Unavailable, "Real email requires a durable MessageDelivery attempt" unless delivery

      send_delivery_payload(delivery)
    end

    # ── HTML Builders ───────────────────────────────────────────────

    def email_wrapper(title_text, &block)
      content = block.call
      <<~HTML
        <!DOCTYPE html>
        <html lang="#{I18n.locale}">
        <head>
          <meta charset="utf-8">
          <meta name="viewport" content="width=device-width, initial-scale=1.0">
        </head>
        <body style="font-family: -apple-system, BlinkMacSystemFont, 'Segoe UI', Roboto, sans-serif; margin: 0; padding: 20px; background-color: #f9fafb;">
          <div style="max-width: 600px; margin: 0 auto; background: white; border-radius: 12px; overflow: hidden; box-shadow: 0 1px 3px rgba(0,0,0,0.1);">
            <div style="background: linear-gradient(135deg, #0e7c7b 0%, #14a3a1 100%); padding: 28px; text-align: center;">
              <h1 style="color: white; margin: 0; font-size: 26px; font-weight: 700; letter-spacing: -0.5px;">HåfaPass</h1>
            </div>
            <div style="padding: 36px 28px;">
              #{content}
            </div>
            <div style="background: #f9fafb; padding: 20px 28px; text-align: center; border-top: 1px solid #e5e7eb;">
              <p style="color: #9ca3af; margin: 0; font-size: 12px;">#{ht('footer')}</p>
            </div>
          </div>
        </body>
        </html>
      HTML
    end

    def build_order_confirmation_html(order, event, tickets, pdfs: nil, current_details: false, catalog_items: nil, catalog_only: nil, delivery: nil)
      catalog_items = order.order_items.includes(:catalog_item).reject(&:item_ticket?).sort_by(&:id) if catalog_items.nil?
      catalog_only = catalog_items.any? && order.order_items.none?(&:item_ticket?) && tickets.empty? if catalog_only.nil?
      guest_order_url = order_access_url(order, delivery: delivery) if order.user_id.nil?
      policy_approval = AgeRestrictions::Resolver.read_only_policy_approval
      age_disclosure = catalog_only ? nil : AgeRestrictions::Presenter.for_order(
        order,
        tickets: tickets,
        locale: I18n.locale,
        policy_approval: policy_approval
      )
      age_section = order_age_disclosure_html(age_disclosure)
      ticket_rows = tickets.map do |ticket|
        row_label = [ticket_type_name(ticket.ticket_type), ticket.pass_child? ? event_title(ticket.event) : nil, ticket.seat_label].compact.join(" — ")
        ticket_age = ticket.pass_parent? ? nil : AgeRestrictions::Presenter.for_ticket(
          ticket,
          order: order,
          locale: I18n.locale,
          policy_approval: policy_approval
        )
        age_line = ticket_age ? %(<br><span style="color: #9a3412; font-size: 12px; font-weight: 600;">#{h(ticket_age[:badge])}</span>) : ""
        <<~HTML
          <tr>
            <td style="padding: 10px 4px; border-bottom: 1px solid #e5e7eb;">#{h(row_label)}<br><span style="color: #6b7280; font-size: 12px;">#{h(ticket.attendee_name)}</span>#{age_line}</td>
            <td style="padding: 10px 4px; border-bottom: 1px solid #e5e7eb;">#{ht("ticket_status.#{ticket.status}")}</td>
            <td style="padding: 10px 4px; border-bottom: 1px solid #e5e7eb;">
              <a href="#{guest_order_url || ticket_url(ticket)}" style="color: #2563eb; text-decoration: none;">#{ht(guest_order_url ? 'order_confirmation.view_order' : 'order_confirmation.view_ticket')}</a>
            </td>
          </tr>
        HTML
      end.join

      discount_row = if order.discount_cents > 0
        "<p style=\"color: #059669; margin: 0 0 4px;\">#{ht('order_confirmation.discount', amount: money(order.discount_cents))}</p>"
      else
        ""
      end
      tickets_link = guest_order_url ? %(<a href="#{guest_order_url}" style="color: #2563eb; text-decoration: none;">#{ht('order_confirmation.view_order')}</a>) : default_tickets_link
      header_style = "padding: 10px 4px; text-align: left; color: #6b7280; font-size: 12px; text-transform: uppercase;"

      catalog_section = if catalog_items.any?
        catalog_rows = catalog_items.map do |item|
          description = item.metadata.is_a?(Hash) && item.metadata["description"].present? ?
            item.metadata["description"] : item.catalog_item&.description.presence
          kind_label = ht("order_confirmation.item_kind.#{item.item_kind}")
          description_html = description ? %(<br><span style="color: #6b7280; font-size: 12px;">#{h(description)}</span>) : ""
          <<~HTML
            <tr>
              <td style="padding: 10px 4px; border-bottom: 1px solid #e5e7eb;">#{h(item.name)} <span style="color: #6b7280; font-size: 12px;">(#{kind_label})</span>#{description_html}</td>
              <td style="padding: 10px 4px; border-bottom: 1px solid #e5e7eb;">#{item.quantity}</td>
              <td style="padding: 10px 4px; border-bottom: 1px solid #e5e7eb;">#{h(money(item.subtotal_cents))}</td>
            </tr>
          HTML
        end.join
        fulfillment_note = if catalog_items.any? { |item| !item.item_donation? }
          %(<p style="color: #6b7280; margin: 16px 0 0; font-size: 14px;">#{ht('order_confirmation.fulfillment_note')}</p>)
        else
          ""
        end
        <<~HTML
          <div style="margin-bottom: 28px;">
            <h3 style="color: #1f2937; margin: 0 0 12px;">#{ht('order_confirmation.items_heading')}</h3>
            <table style="width: 100%; table-layout: fixed; font-size: 14px; overflow-wrap: anywhere; border-collapse: collapse;">
              <thead>
                <tr style="background: #f9fafb;">
                  <th style="#{header_style} width: 58%;">#{ht('order_confirmation.item_column')}</th>
                  <th style="#{header_style} width: 14%;">#{ht('order_confirmation.quantity_column')}</th>
                  <th style="#{header_style} width: 28%;">#{ht('order_confirmation.amount_column')}</th>
                </tr>
              </thead>
              <tbody>#{catalog_rows}</tbody>
            </table>
            #{fulfillment_note}
          </div>
        HTML
      else
        ""
      end

      # Catalog-only orders show their items and order link without ticket tables.
      # A buyer who transferred every ticket gets no empty table or entry instructions.
      tickets_section = if catalog_only
        <<~HTML
          <p style="color: #6b7280; margin: 0; font-size: 14px;">
            #{ht('order_confirmation.catalog_order_link', links: { tickets_link: tickets_link })}
          </p>
        HTML
      elsif tickets.empty?
        <<~HTML
          <p style="color: #6b7280; margin: 0; font-size: 14px;">
            #{ht('order_confirmation.all_transferred', links: { tickets_link: tickets_link })}
          </p>
        HTML
      else
        <<~HTML
          <h3 style="color: #1f2937; margin: 0 0 12px;">#{ht('order_confirmation.tickets_heading')}</h3>
          <table style="width: 100%; table-layout: fixed; font-size: 14px; overflow-wrap: anywhere; border-collapse: collapse;">
            <thead>
              <tr style="background: #f9fafb;">
                <th style="#{header_style} width: 40%;">#{ht('order_confirmation.type_column')}</th>
                <th style="#{header_style}">#{ht('order_confirmation.status_column')}</th>
                <th style="#{header_style}">#{ht('order_confirmation.ticket_column')}</th>
              </tr>
            </thead>
            <tbody>#{ticket_rows}</tbody>
          </table>

          <p style="color: #6b7280; margin: 28px 0 0; font-size: 14px;">
            #{ht('order_confirmation.entry_instructions', links: { tickets_link: tickets_link })}
          </p>
          #{pdf_attachment_note(pdfs, tickets_link: tickets_link)}
        HTML
      end

      seller = SellerIdentity.for_event(event)
      heading_key = if current_details
        "order_confirmation.current_heading"
      elsif catalog_only
        "order_confirmation.catalog_heading"
      else
        "order_confirmation.heading"
      end
      heading = t(heading_key)
      email_wrapper(current_details ? heading : t("order_confirmation.title")) do
        <<~HTML
          <h2 style="color: #1f2937; margin: 0 0 8px; font-size: 22px;">#{h(heading)}</h2>
          <p style="color: #6b7280; margin: 0 0 28px;">#{ht('order_confirmation.thanks', name: order.buyer_name)}</p>

          <div style="background: #f3f4f6; border-radius: 10px; padding: 20px; margin-bottom: 28px;">
            <h3 style="color: #1f2937; margin: 0 0 8px;">#{h(event_title(event))}</h3>
            <p style="color: #6b7280; margin: 0 0 4px;">#{h(format_event_date(event))}</p>
            <p style="color: #6b7280; margin: 0 0 8px;">#{h(event.venue_name)}</p>
            <p style="color: #6b7280; margin: 0; font-size: 13px;">#{h(seller.line)}</p>
          </div>

          <div style="margin-bottom: 28px;">
            <h3 style="color: #1f2937; margin: 0 0 12px;">#{ht('order_confirmation.summary')}</h3>
            <p style="color: #6b7280; margin: 0 0 4px;">#{ht('order_confirmation.reference', reference: order.reference)}</p>
            <p style="color: #1f2937; font-weight: 700; margin: 0 0 8px;"><strong>#{ht('order_confirmation.total', amount: money(order.total_cents))}</strong></p>
            <p style="color: #6b7280; margin: 0 0 4px;">#{ht('order_confirmation.subtotal', amount: money(order.subtotal_cents))}</p>
            #{discount_row}
            <p style="color: #6b7280; margin: 0 0 4px;">#{ht('order_confirmation.service_fee', amount: money(order.service_fee_cents))}</p>
            <p style="color: #9ca3af; margin: 12px 0 0; font-size: 12px; line-height: 1.5;">
              #{ht('order_confirmation.seller_disclosure', seller: seller.seller_name, service: seller.ticketing_service,
                operator: seller.operator_name)}
            </p>
          </div>

          #{age_section}
          #{catalog_section}
          #{tickets_section}
          #{event_venue_directions_section_html(event)}
        HTML
      end
    end

    def build_ticket_reminder_html(order, event, tickets, delivery: nil, platform_name: nil)
      guest = order.user_id.nil?
      guest_revoked = guest && order.guest_access_revoked_at.present?
      recover_url = "#{frontend_url}/orders/recover"

      primary_url, primary_cta = if guest_revoked
        [recover_url, ht("ticket_reminder.cta_recover")]
      elsif guest
        candidate = order_access_url(order, delivery: delivery)
        if candidate.include?("#guest_token=")
          [candidate, ht("ticket_reminder.cta_guest")]
        else
          [recover_url, ht("ticket_reminder.cta_recover")]
        end
      else
        [order_access_url(order, delivery: delivery), ht("ticket_reminder.cta_account")]
      end

      ticket_rows = tickets.map do |ticket|
        row_url = guest ? primary_url : ticket_url(ticket)
        row_label = ht(guest ? "order_confirmation.view_order" : "order_confirmation.view_ticket")
        <<~HTML
          <tr>
            <td style="padding: 10px 4px; border-bottom: 1px solid #e5e7eb;">#{h([ticket_type_name(ticket.ticket_type), ticket.seat_label].compact.join(" — "))}<br><span style="color: #6b7280; font-size: 12px;">#{h(ticket.attendee_name)}</span></td>
            <td style="padding: 10px 4px; border-bottom: 1px solid #e5e7eb; text-align: right;">
              <a href="#{h(row_url)}" style="color: #2563eb; text-decoration: none;">#{row_label}</a>
            </td>
          </tr>
        HTML
      end.join

      intro = if order.buyer_name.present?
        ht("ticket_reminder.intro", name: order.buyer_name, event: event_title(event))
      else
        ht("ticket_reminder.intro_anonymous", event: event_title(event))
      end

      doors_row = if event.doors_open_at.present?
        %(<p style="color: #6b7280; margin: 0 0 4px;">#{ht('ticket_reminder.doors_open', time: format_local_datetime(event.doors_open_at, event.timezone))}</p>)
      else
        ""
      end

      venue_row = if event.venue_name.present?
        %(<p style="color: #6b7280; margin: 0 0 8px;">#{h(event.venue_name)}</p>)
      else
        ""
      end

      apple_wallet = Wallet::ApplePassGenerator.enabled?
      google_wallet = Wallet::GoogleSaveLink.enabled?
      wallet_key = if apple_wallet && google_wallet
        "ticket_reminder.wallet_both"
      elsif apple_wallet
        "ticket_reminder.wallet_apple"
      elsif google_wallet
        "ticket_reminder.wallet_google"
      else
        "ticket_reminder.wallet_offline"
      end

      secondary_note = if guest_revoked
        recover_link = %(<a href="#{h(recover_url)}" style="color: #0e7c7b; font-weight: 600; text-decoration: underline;">#{ht('ticket_reminder.cta_recover')}</a>)
        %(<p style="color: #6b7280; margin: 12px 0 0; font-size: 14px;">#{ht('ticket_reminder.recover_note', links: { recover_link: recover_link })}</p>)
      elsif !guest
        %(<p style="color: #6b7280; margin: 12px 0 0; font-size: 14px;">#{ht('ticket_reminder.my_tickets_note', links: { tickets_link: default_tickets_link })}</p>)
      else
        ""
      end

      seller = SellerIdentity.for_event(event, platform_name: platform_name)
      email_wrapper(t("ticket_reminder.title")) do
        <<~HTML
          <h2 style="color: #1f2937; margin: 0 0 8px; font-size: 22px;">#{ht('ticket_reminder.heading')}</h2>
          <p style="color: #4b5563; margin: 0 0 24px;">#{intro}</p>

          <div style="background: #f3f4f6; border-radius: 10px; padding: 20px; margin-bottom: 24px;">
            <h3 style="color: #1f2937; margin: 0 0 8px;">#{h(event_title(event))}</h3>
            <p style="color: #6b7280; margin: 0 0 4px;">#{h(format_event_date(event))}</p>
            #{doors_row}
            #{venue_row}
            <p style="color: #6b7280; margin: 0 0 4px; font-size: 13px;">#{ht('ticket_reminder.reference', reference: order.reference)}</p>
            <p style="color: #6b7280; margin: 0; font-size: 13px;">#{h(seller.line)}</p>
          </div>

          <p style="margin: 0 0 20px;">
            <a href="#{h(primary_url)}" style="display: inline-block; background: #0e7c7b; color: white; padding: 14px 28px; border-radius: 10px; text-decoration: none; font-weight: 600;">#{primary_cta}</a>
          </p>

          <p style="color: #4b5563; margin: 0 0 20px; font-size: 14px;">#{ht(wallet_key)}</p>
          #{secondary_note}

          <div style="margin-top: 24px;">
            <h3 style="color: #1f2937; margin: 0 0 12px;">#{ht('ticket_reminder.tickets_heading')}</h3>
            <table style="width: 100%; table-layout: fixed; font-size: 14px; overflow-wrap: anywhere; border-collapse: collapse;">
              <tbody>#{ticket_rows}</tbody>
            </table>
          </div>

          #{event_venue_directions_section_html(event)}
        HTML
      end
    end

    def build_ticket_email_html(ticket, event, ticket_type, pdfs: nil)
      age_notice = age_disclosure_lines_html(AgeRestrictions::Presenter.for_ticket(ticket, locale: I18n.locale))
      email_wrapper(t("ticket.heading")) do
        <<~HTML
          <div style="text-align: center;">
            <h2 style="color: #1f2937; margin: 0 0 8px; font-size: 22px;">#{ht('ticket.heading')}</h2>
            <p style="color: #6b7280; margin: 0 0 28px;">#{h(event_title(event))}</p>

            <div style="background: #f3f4f6; border-radius: 10px; padding: 28px; margin-bottom: 28px;">
              <p style="color: #1f2937; font-weight: 600; margin: 0 0 4px;">#{h(ticket_type_name(ticket_type))}</p>
              #{ticket.seat_label ? "<p style=\"color: #1f2937; margin: 0 0 4px;\">#{h(ticket.seat_label)}</p>" : ""}
              <p style="color: #6b7280; margin: 0 0 4px;">#{h(format_event_date(event))}</p>
              <p style="color: #6b7280; margin: 0;">#{h(event.venue_name)}</p>
              #{age_notice}
            </div>

            <p style="margin: 0 0 20px;">
              <a href="#{ticket_url(ticket)}" style="display: inline-block; background: linear-gradient(135deg, #e85a4f 0%, #d64545 100%); color: white; padding: 14px 32px; border-radius: 10px; text-decoration: none; font-weight: 600; font-size: 16px;">#{ht('ticket.view')}</a>
            </p>

            #{event_venue_directions_html(event, include_address: true)}

            <p style="color: #6b7280; font-size: 14px; margin: 0;">#{ht('ticket.entry_instructions')}</p>
            <p style="color: #9ca3af; font-size: 12px; margin: 16px 0 0;">#{h(SellerIdentity.for_event(event).line)}</p>
            #{pdf_attachment_note(pdfs)}
          </div>
        HTML
      end
    end

    def build_event_cancelled_html(change, order, holder:, delivery: nil)
      title = event_title(change.event)
      heading = t("event_cancelled.heading", event: title)
      link = holder ? "#{frontend_url}/my-tickets" : order_access_url(order, delivery: delivery)
      body = email_wrapper(heading) do
        <<~HTML
          <h2 style="color:#1f2937">#{h(heading)}</h2>
          <p style="color:#6b7280">#{ht(holder ? 'event_cancelled.holder_body' : 'event_cancelled.body')}</p>
          #{event_change_reasons_html([change])}
          <a href="#{h(link)}">#{ht(holder ? 'event_change.view_tickets' : 'event_cancelled.view_order')}</a>
        HTML
      end
      [body, safe_subject(t("event_cancelled.subject", event: title))]
    end

    # One notice describes the newest change and any earlier ones it replaced:
    # before comes from the oldest change in the burst (or, for an order placed
    # partway through, the event as it was bought), after from the newest.
    def build_event_change_html(change, order, holder:, delivery: nil)
      event = change.event
      title = event_title(event)
      burst = change.notice_burst_for(order)
      before = burst.first.before_data.to_h.stringify_keys
      after = change.after_data.to_h.stringify_keys
      rows = event_change_rows(before, after, event.timezone)
      start_moved = rows.any? { |row| row[:key] == "starts_at" }
      kind = if change.change_type == "postponed" then "postponed"
      elsif start_moved then "new_date"
      elsif rows.any? { |row| %w[venue map_pin getting_there].include?(row[:key]) } then "venue"
      else "updated"
      end
      heading = t("event_change.heading.#{kind}", event: title)
      original_start = parse_change_time(before["starts_at"])
      notes = []
      if kind == "postponed" || after["status"] == "postponed"
        notes << ht("event_change.postponed_note")
        notes << ht("event_change.original_date", date: format_local_datetime(original_start, event.timezone)) if original_start && !start_moved
      end
      notes << event_change_choice_html(order, change) unless holder
      link = holder ? "#{frontend_url}/my-tickets" : order_access_url(order, delivery: delivery)
      cta = holder ? ht("event_change.view_tickets") : ht("event_change.review_order", reference: order.reference)
      body = email_wrapper(heading) do
        <<~HTML
          <h2 style="color: #1f2937; margin: 0 0 8px; font-size: 22px;">#{h(heading)}</h2>
          <p style="color: #6b7280; margin: 0 0 20px;">#{ht(holder ? 'event_change.holder_intro' : 'event_change.intro')}</p>
          #{event_change_table_html(rows)}
          #{event_change_reasons_html(burst)}
          #{notes.map { |note| %(<p style="color: #374151; margin: 0 0 16px;">#{note}</p>) }.join}
          <a href="#{h(link)}" style="display: inline-block; background: #0e7c7b; color: white; text-decoration: none; padding: 14px 28px; border-radius: 10px; font-weight: 600;">#{cta}</a>
          #{rows.any? { |row| %w[venue map_pin getting_there].include?(row[:key]) } ? event_venue_directions_html(event, include_address: false, include_notes: false) : ""}
        HTML
      end
      [body, safe_subject(t("event_change.subject.#{kind}", event: title))]
    end

    def build_pass_event_cancelled_html(change, order, holder: false, delivery: nil)
      title = event_title(change.event)
      pass_title = event_title(order.event)
      heading = t("pass_event_change.cancelled_heading", event: title)
      link = holder ? "#{frontend_url}/my-tickets" : order_access_url(order, delivery: delivery)
      cta = ht(holder ? "event_change.view_tickets" : "pass_event_change.view_pass")
      body = email_wrapper(heading) do
        <<~HTML
          <h2 style="color: #1f2937; margin: 0 0 8px; font-size: 22px;">#{h(heading)}</h2>
          <p style="color: #374151; margin: 0 0 16px;">#{ht('pass_event_change.cancelled_body', event: title, pass_event: pass_title)}</p>
          #{event_change_reasons_html([change])}
          <a href="#{h(link)}" style="display: inline-block; background: #0e7c7b; color: white; text-decoration: none; padding: 14px 28px; border-radius: 10px; font-weight: 600;">#{cta}</a>
        HTML
      end
      [body, safe_subject(t("pass_event_change.cancelled_subject", event: title))]
    end

    def build_pass_event_change_html(change, order, holder: false, delivery: nil)
      event = change.event
      title = event_title(event)
      pass_title = event_title(order.event)
      burst = change.notice_burst_for(order)
      before = burst.first.before_data.to_h.stringify_keys
      after = change.after_data.to_h.stringify_keys
      rows = event_change_rows(before, after, event.timezone)
      start_moved = rows.any? { |row| row[:key] == "starts_at" }
      kind = if change.change_type == "postponed" then "postponed"
      elsif start_moved then "new_date"
      elsif rows.any? { |row| %w[venue map_pin getting_there].include?(row[:key]) } then "venue"
      else "updated"
      end
      heading = t("event_change.heading.#{kind}", event: title)
      original_start = parse_change_time(before["starts_at"])
      notes = []
      if kind == "postponed" || after["status"] == "postponed"
        notes << ht("pass_event_change.postponed_note")
        notes << ht("event_change.original_date", date: format_local_datetime(original_start, event.timezone)) if original_start && !start_moved
      end
      notes << ht("pass_event_change.informational_note", pass_event: pass_title)
      link = holder ? "#{frontend_url}/my-tickets" : order_access_url(order, delivery: delivery)
      cta = ht(holder ? "event_change.view_tickets" : "pass_event_change.view_pass")
      body = email_wrapper(heading) do
        <<~HTML
          <h2 style="color: #1f2937; margin: 0 0 8px; font-size: 22px;">#{h(heading)}</h2>
          <p style="color: #6b7280; margin: 0 0 20px;">#{ht('pass_event_change.intro', pass_event: pass_title)}</p>
          #{event_change_table_html(rows)}
          #{event_change_reasons_html(burst)}
          #{notes.map { |note| %(<p style="color: #374151; margin: 0 0 16px;">#{note}</p>) }.join}
          <a href="#{h(link)}" style="display: inline-block; background: #0e7c7b; color: white; text-decoration: none; padding: 14px 28px; border-radius: 10px; font-weight: 600;">#{cta}</a>
          #{rows.any? { |row| %w[venue map_pin getting_there].include?(row[:key]) } ? event_venue_directions_html(event, include_address: false, include_notes: false) : ""}
        HTML
      end
      [body, safe_subject(t("event_change.subject.#{kind}", event: title))]
    end

    def event_venue_directions_section_html(event)
      inner = event_venue_directions_html(event, include_address: true)
      return "" if inner.blank?

      <<~HTML
        <div style="margin-top: 24px; padding-top: 20px; border-top: 1px solid #e5e7eb;">
          #{event.venue_name.present? ? %(<p style="color: #1f2937; font-weight: 600; margin: 0 0 4px;">#{h(event.venue_name)}</p>) : ""}
          #{inner}
        </div>
      HTML
    end

    def event_venue_directions_html(event, include_address: true, include_notes: true)
      public_loc = VenueDirections.public_location(event)
      return "" unless public_loc

      parts = []
      if include_address && event.venue_address.present?
        parts << %(<p style="color: #6b7280; margin: 0 0 4px;">#{h(event.venue_address)}</p>)
      end
      if include_notes && public_loc.getting_there_notes.present?
        notes = h(public_loc.getting_there_notes).gsub("\n", "<br>")
        parts << %(<p style="color: #4b5563; margin: 6px 0 6px; font-size: 13px;"><strong>#{ht('getting_there')}</strong> #{notes}</p>)
      end
      if (directions_url = VenueDirections.google_maps_url(event, locale: I18n.locale))
        parts << %(<p style="margin: 12px 0 0;"><a href="#{h(directions_url)}" style="color: #0e7c7b; font-weight: 600; text-decoration: underline;">#{ht('get_directions')}</a></p>)
      end
      parts.join
    end

    def event_change_rows(before, after, zone)
      changed = EventChange.changed_snapshot_keys(before, after)
      rows = (EventChange::NOTICE_TIME_KEYS & changed).map do |key|
        { key: key, label: t("event_change.labels.#{key}"),
          was: format_local_datetime(parse_change_time(before[key]), zone) || t("event_change.not_set"),
          now: format_local_datetime(parse_change_time(after[key]), zone) || t("event_change.not_set") }
      end
      if changed.include?("venue")
        venue_text = ->(data) { EventChange::NOTICE_VENUE_ADDRESS_KEYS.map { |key| data[key].to_s.strip }.compact_blank.join(", ") }
        address_keys = EventChange::NOTICE_VENUE_ADDRESS_KEYS.select { |key| before.key?(key) && after.key?(key) }
        if address_keys.any? { |key| before[key].to_s.strip != after[key].to_s.strip }
          rows << { key: "venue", label: t("event_change.labels.venue"),
            was: venue_text.call(before).presence || t("event_change.not_set"),
            now: venue_text.call(after).presence || t("event_change.not_set") }
        end

        if before.key?("latitude") && after.key?("latitude") && before.key?("longitude") && after.key?("longitude")
          before_coords = VenueDirections.formatted_coordinates(before["latitude"], before["longitude"])
          after_coords = VenueDirections.formatted_coordinates(after["latitude"], after["longitude"])
          if before_coords != after_coords
            rows << { key: "map_pin", label: t("event_change.labels.map_pin"),
              was: before_coords.presence || t("event_change.not_set"),
              now: after_coords.presence || t("event_change.not_set") }
          end
        end

        if before.key?("getting_there_notes") && after.key?("getting_there_notes") &&
            before["getting_there_notes"].to_s.strip != after["getting_there_notes"].to_s.strip
          rows << { key: "getting_there", label: t("event_change.labels.getting_there"),
            was: before["getting_there_notes"].to_s.strip.presence || t("event_change.not_set"),
            now: after["getting_there_notes"].to_s.strip.presence || t("event_change.not_set") }
        end
      end
      rows
    end

    def parse_change_time(value)
      Time.zone.parse(value.to_s) if value.present?
    rescue ArgumentError
      nil
    end

    def event_change_table_html(rows)
      return "" if rows.empty?

      cells = rows.map do |row|
        <<~HTML
          <tr>
            <td style="padding: 10px 4px; border-bottom: 1px solid #e5e7eb; font-weight: 600; color: #1f2937; vertical-align: top;">#{h(row[:label])}</td>
            <td style="padding: 10px 4px; border-bottom: 1px solid #e5e7eb; color: #374151;">#{ht('event_change.was', value: row[:was])}<br><strong>#{ht('event_change.now', value: row[:now])}</strong></td>
          </tr>
        HTML
      end
      %(<table style="width: 100%; border-collapse: collapse; margin: 0 0 20px;">#{cells.join}</table>)
    end

    def event_change_reasons_html(changes)
      changes.filter_map { |item| item.reason.to_s.strip.presence }.uniq.map do |reason|
        %(<p style="color: #374151; margin: 0 0 16px;">#{ht('event_change.organizer_reason', reason: reason)}</p>)
      end.join
    end

    # Matches the order page: a refund choice only where the policy offers one.
    def event_change_choice_html(order, change)
      eligibility = EventChangeRefundEligibility.call(order: order, change: change)
      if eligibility.eligible?
        if eligibility.deadline_at
          ht("event_change.refund_until", deadline: format_local_datetime(eligibility.deadline_at, change.event.timezone))
        else
          ht("event_change.refund_open")
        end
      else
        ht("event_change.no_refund")
      end
    end

    def build_order_recovery_html(order)
      link = order_recovery_access_url(order)
      email_wrapper(t("order_recovery.title")) do
        <<~HTML
          <h2 style="color: #1f2937; margin: 0 0 8px; font-size: 22px;">#{ht('order_recovery.heading')}</h2>
          <p style="color: #6b7280; margin: 0 0 24px;">#{ht('order_recovery.intro', reference: order.reference)}</p>
          <p style="margin: 0 0 20px;">
            <a href="#{link}" style="display: inline-block; background: #0e7c7b; color: white; padding: 14px 28px; border-radius: 10px; text-decoration: none; font-weight: 600;">#{ht('order_recovery.cta')}</a>
          </p>
          <p style="color: #6b7280; font-size: 13px; margin: 0;">#{ht('order_recovery.link_note')}</p>
        HTML
      end
    end

    def build_order_recovery_list_html(orders, truncated: false)
      # Build signed links without locking or writing order rows; a concurrent
      # revocation simply makes any emailed link invalid when opened (fails closed).
      items_html = orders.map do |order|
        link = order_recovery_access_url(order)
        title = h((order.event && event_title(order.event)).presence || t("order_recovery.list_event_fallback"))
        <<~ITEM
          <div style="border: 1px solid #e5e7eb; border-radius: 10px; padding: 16px; margin-bottom: 12px;">
            <p style="color: #1f2937; font-weight: 600; margin: 0 0 4px;">#{title}</p>
            <p style="color: #6b7280; font-size: 13px; margin: 0 0 12px;">#{ht('order_recovery.list_order', reference: order.reference)}</p>
            <a href="#{link}" style="display: inline-block; background: #0e7c7b; color: white; padding: 10px 20px; border-radius: 8px; text-decoration: none; font-weight: 600; font-size: 14px;">#{ht('order_recovery.cta')}</a>
          </div>
        ITEM
      end.join("\n")

      recovery_url = ERB::Util.html_escape("#{frontend_url}/orders/recover")
      cap_notice = if truncated
        <<~NOTE
          <p style="color: #6b7280; font-size: 13px; margin: 16px 0 0;">#{ht('order_recovery.list_truncated', count: orders.size,
            links: { recover_link: %(<a href="#{recovery_url}" style="color: #0e7c7b; font-weight: 600;">#{ht('order_recovery.recover_link')}</a>) })}</p>
        NOTE
      else
        ""
      end

      email_wrapper(t("order_recovery.title")) do
        <<~HTML
          <h2 style="color: #1f2937; margin: 0 0 8px; font-size: 22px;">#{ht('order_recovery.list_heading')}</h2>
          <p style="color: #6b7280; margin: 0 0 20px;">#{ht('order_recovery.list_intro')}</p>
          #{items_html}
          #{cap_notice}
          <p style="color: #6b7280; font-size: 13px; margin: 16px 0 0;">#{ht('order_recovery.list_link_note')}</p>
        HTML
      end
    end

    # The cancelled included night a pro-rated pass refund is for.
    def pass_night_event(refund)
      event_id = refund.pass_night&.fetch("event_id", nil)
      event_id && Event.find_by(id: event_id)
    end

    def build_refund_notification_html(order, event, refund:)
      night = pass_night_event(refund)
      return build_pass_night_refund_html(order, event, night, refund: refund) if night

      amount_cents = refund.amount_cents
      amount_str = if amount_cents >= order.total_cents
        t("refund.full")
      else
        t("refund.partial", amount: money(amount_cents))
      end
      late_capture = refund.reason == Commerce::LateCaptureRefund::REASON
      reason = if refund.reason.present? && !late_capture
        "<p style=\"color: #6b7280; margin: 0 0 12px;\"><strong>#{ht('refund.reason')}</strong> #{h(refund.reason)}</p>"
      else
        ""
      end

      cancellation = event.cancelled? && refund.provider == "stripe" && !late_capture
      returned_key = case refund.provider
      when "stripe" then "refund.returned"
      when "door_cash" then "refund.returned_cash"
      else "refund.returned_door_card"
      end
      heading = if late_capture
        t("refund.late_capture_heading")
      else
        cancellation ? t("refund.cancelled_heading") : t("refund.heading")
      end
      body = if late_capture
        ht("refund.late_capture_body", event: event_title(event), amount: money(amount_cents))
      elsif cancellation
        ht("refund.cancelled_body", event: event_title(event), amount: money(amount_cents))
      else
        ht("refund.body", event: event_title(event))
      end
      email_wrapper(heading) do
        <<~HTML
          <h2 style="color: #1f2937; margin: 0 0 8px; font-size: 22px;">#{h(heading)}</h2>
          <p style="color: #6b7280; margin: 0 0 28px;">#{body}</p>

          <div style="background: #f0fdf4; border: 1px solid #bbf7d0; border-radius: 10px; padding: 20px; margin-bottom: 28px;">
            <p style="color: #166534; font-weight: 600; margin: 0 0 8px;">#{h(amount_str)}</p>
            <p style="color: #166534; margin: 0;">#{ht(returned_key, amount: money(amount_cents))}</p>
          </div>

          #{reason}

          <p style="color: #6b7280; font-size: 14px; margin: 0;">#{ht('refund.questions')}</p>
        HTML
      end
    end

    # A pass holder's share for one cancelled night. The other nights stay
    # valid unless this refund returned the rest of the pass.
    def build_pass_night_refund_html(order, pass_event, night, refund:)
      amount = money(refund.amount_cents)
      heading = t("refund.pass_night_heading", event: event_title(night))
      remaining = refund.preserves_tickets? ? ht("refund.pass_night_remaining", pass_event: event_title(pass_event)) :
        ht("refund.pass_night_final", pass_event: event_title(pass_event))
      returned_key = case refund.provider
      when "stripe" then "refund.returned"
      when "door_cash" then "refund.returned_cash"
      else "refund.returned_door_card"
      end
      email_wrapper(heading) do
        <<~HTML
          <h2 style="color: #1f2937; margin: 0 0 8px; font-size: 22px;">#{h(heading)}</h2>
          <p style="color: #6b7280; margin: 0 0 12px;">#{ht("refund.pass_night_body", event: event_title(night),
            pass_event: event_title(pass_event), amount: amount)}</p>
          <p style="color: #6b7280; margin: 0 0 28px;">#{remaining}</p>

          <div style="background: #f0fdf4; border: 1px solid #bbf7d0; border-radius: 10px; padding: 20px; margin-bottom: 28px;">
            <p style="color: #166534; font-weight: 600; margin: 0 0 8px;">#{h(t("refund.partial", amount: amount))}</p>
            <p style="color: #166534; margin: 0;">#{ht(returned_key, amount: amount)}</p>
          </div>

          <p style="color: #6b7280; font-size: 14px; margin: 0;">#{ht('refund.questions')}</p>
        HTML
      end
    end

    def build_guest_list_html(guest_entry, event)
      age_notice = age_disclosure_lines_html(
        AgeRestrictions::Presenter.for_ticket_type(
          event: event,
          ticket_type: guest_entry.ticket_type,
          locale: I18n.locale,
          redact_non_public_pass_nights: true
        )
      )
      email_wrapper(t("guest_list.title")) do
        <<~HTML
          <div style="text-align: center;">
            <h2 style="color: #1f2937; margin: 0 0 8px; font-size: 22px;">#{ht('guest_list.heading')}</h2>
            <p style="color: #6b7280; margin: 0 0 28px;">#{ht('guest_list.intro', name: guest_entry.guest_name)}</p>

            <div style="background: #f3f4f6; border-radius: 10px; padding: 28px; margin-bottom: 28px;">
              <h3 style="color: #1f2937; margin: 0 0 8px;">#{h(event_title(event))}</h3>
              <p style="color: #6b7280; margin: 0 0 4px;">#{h(format_event_date(event))}</p>
              <p style="color: #6b7280; margin: 0;">#{h(event.venue_name)}</p>
              <p style="color: #1f2937; font-weight: 600; margin: 12px 0 0;">#{ht('guest_list.quantity', ticket_type: ticket_type_name(guest_entry.ticket_type), quantity: guest_entry.quantity)}</p>
              #{age_notice}
            </div>

            #{guest_entry.notes.present? ? "<p style=\"color: #6b7280; margin: 0 0 20px;\"><em>#{ERB::Util.html_escape(guest_entry.notes)}</em></p>" : ""}

            <p style="color: #6b7280; font-size: 14px; margin: 0;">#{ht('guest_list.entry')}</p>
          </div>
        HTML
      end
    end

    def build_waitlist_notification_html(entry, event, event_url, footer)
      greeting = entry.name.present? ? ht("waitlist.greeting", name: entry.name) : ht("waitlist.greeting_anonymous")
      email_wrapper(t("waitlist.title")) do
        <<~HTML
          <div style="text-align: center;">
            <h2 style="color: #1f2937; margin: 0 0 8px; font-size: 22px;">#{ht('waitlist.heading')}</h2>
            <p style="color: #6b7280; margin: 0 0 28px;">#{greeting}</p>

            <div style="background: #f3f4f6; border-radius: 10px; padding: 28px; margin-bottom: 28px;">
              <h3 style="color: #1f2937; margin: 0 0 8px;">#{h(event_title(event))}</h3>
              <p style="color: #6b7280; margin: 0 0 4px;">#{h(format_event_date(event))}</p>
              <p style="color: #6b7280; margin: 0;">#{h(event.venue_name)}</p>
            </div>

            <p style="color: #6b7280; margin: 0 0 24px;">#{ht('waitlist.deadline')}</p>

            <a href="#{event_url}" style="display: inline-block; background: linear-gradient(135deg, #0e7c7b 0%, #14a3a1 100%); color: white; text-decoration: none; padding: 14px 32px; border-radius: 10px; font-weight: 600; font-size: 16px;">#{ht('waitlist.cta')}</a>
            #{event_venue_directions_html(event, include_address: true)}
            #{footer}
          </div>
        HTML
      end
    end

    # Worded from what was actually attached: everything, the first few of a
    # large order, or only the tickets that can be used right now.
    def pdf_attachment_note(pdfs, tickets_link: nil)
      return "" unless pdfs&.any?

      count = pdfs.attachments.length
      text = if pdfs.complete?
        count == 1 ? ht("pdf_note.single") : ht("pdf_note.all", count: count)
      elsif pdfs.capped?
        ht("pdf_note.capped", count: count, links: { tickets_link: tickets_link || default_tickets_link })
      else
        ht("pdf_note.partial", count: count, total: pdfs.ticket_count, links: { tickets_link: tickets_link || default_tickets_link })
      end
      %(<p style="color: #6b7280; margin: 12px 0 0; font-size: 14px;">#{text}</p>)
    end

    def default_tickets_link
      %(<a href="#{frontend_url}/my-tickets" style="color: #2563eb; text-decoration: none;">#{ht('my_tickets')}</a>)
    end

    def ticket_url(ticket)
      "#{frontend_url}/tickets/#{ticket.display_credential}"
    end

    def order_access_url(order, delivery: nil)
      token = if order.user_id.nil?
        # Never acquire an order row lock while holding the delivery lock
        # (docs/LOCKING.md). Pre-lock preparation (checkout, release, resend,
        # recovery, and MessageDeliveryJob's pre-lock access refresh) issues or
        # extends guest access under the order lock beforehand; rendering under
        # the delivery lock uses the read-only credential builder so concurrent
        # erasure cannot deadlock. Outside a delivery lock, issue! preserves
        # guest-link expiry extension (for example when an event is postponed).
        if delivery&.rendering_under_delivery_lock
          GuestOrderAccess.credential_for(order)
        else
          GuestOrderAccess.issue!(order)
        end
      end
      base = "#{frontend_url}/orders/#{order.id}/confirmation"
      # The fragment never reaches servers, proxies or access logs; the page
      # reads it, stores it and removes it from the address bar.
      token ? "#{base}#guest_token=#{ERB::Util.url_encode(token)}" : base
    end

    # Read-only order link builder for recovery rendering: OrderRecoveryRequestJob
    # already issued/extended guest access under the order lock, so the render
    # path takes no order row locks and writes nothing to orders. A concurrent
    # revocation or anonymization simply makes the emailed link invalid when
    # opened (fails closed).
    def order_recovery_access_url(order)
      token = GuestOrderAccess.credential_for(order)
      base = "#{frontend_url}/orders/#{order.id}/confirmation"
      token ? "#{base}#guest_token=#{ERB::Util.url_encode(token)}" : base
    end

    def frontend_url
      PublicSiteUrl.frontend
    end

    def format_event_date(event)
      format_local_datetime(event.starts_at, event.timezone)
    end

    # Event times and deadlines always name the venue time zone.
    # Word order, month names and AM/PM follow the email language.
    def format_local_datetime(time, zone)
      return nil unless time

      local = time.in_time_zone(zone.presence || "Pacific/Guam")
      text = t("formats.event_datetime",
        month_name: Array(t("formats.month_names"))[local.month - 1], day: local.day,
        year: local.year, hour: local.strftime("%-I"), minute: local.strftime("%M"),
        meridiem: t(local.hour < 12 ? "formats.am" : "formats.pm"),
        zone: local.time_zone.tzinfo.identifier == "Pacific/Guam" ? t("formats.guam_time") : local.strftime("%Z"))
      text.strip
    end

    # Buyer emails are written in the language recorded on the order, waitlist
    # entry or transfer; anything else is English.
    def in_locale(locale, &)
      I18n.with_locale(AppLocale.enabled?(locale.to_s) ? AppLocale.i18n_locale(locale) : :en, &)
    end

    # One buyer locale for several orders: the locale they all share, else
    # English, so a single email never mixes languages.
    def shared_order_locale(orders)
      locales = orders.map { |order| order.locale.presence || AppLocale::DEFAULT }.uniq
      locales.one? ? locales.first : AppLocale::DEFAULT
    end

    # The order's locale only when the email goes to that order's buyer; anyone
    # else (a ticket holder, a different requester) gets English.
    def buyer_order_locale(order, recipient)
      return AppLocale::DEFAULT unless order && recipient.present?
      return AppLocale::DEFAULT unless order.buyer_email.to_s.strip.casecmp?(recipient.to_s.strip)

      order.locale
    end

    # A translation that is missing, blank (including Unicode whitespace) or
    # does not keep the English placeholders renders in English instead.
    def t(key, **values)
      full_key = "emails.#{key}"
      return I18n.t(full_key, **values) if I18n.locale == :en

      english = I18n.t(full_key, locale: :en)
      return I18n.t(full_key, **values) unless english.is_a?(String) || english.is_a?(Array)

      localized = I18nTargetFallback.compatible_tree(english, I18n.t(full_key, fallback: false, default: nil))
      text = localized.nil? ? english : localized
      text.is_a?(String) && values.any? ? I18n.interpolate(text, values) : text
    rescue I18n::MissingInterpolationArgument, I18n::ReservedInterpolationKey
      I18n.t(full_key, locale: :en, **values)
    end

    # Escaped copy; `links` fills %{placeholders} with trusted HTML after escaping.
    def ht(key, links: {}, **values)
      tokens = links.keys.each_with_index.to_h { |name, index| [name, "LINKTOKEN#{index}X"] }
      text = h(t(key, **values, **tokens))
      tokens.each { |name, token| text = text.sub(token, links.fetch(name)) }
      text
    end

    def event_title(event)
      event.content_for(I18n.locale)[:title]
    end

    # Issued tickets (emails, PDFs, My Tickets, door lists) all use the
    # organizer's own ticket names so buyers and door staff see the same words.
    def ticket_type_name(ticket_type)
      ticket_type.name
    end

    def money(cents)
      UsdMoney.format_cents(cents)
    end

    def inviter_name(user)
      return "The HåfaPass team" unless user

      [user.first_name, user.last_name].compact.join(" ").presence || user.email.presence || "The HåfaPass team"
    end

    def format_invitation_expiry(time)
      time&.in_time_zone("Pacific/Guam")&.strftime("%B %-d, %Y at %-I:%M %p Guam time") || "soon"
    end

    def order_age_disclosure_html(disclosure)
      presentation = AgeRestrictions::Presenter.order_presentation(disclosure, locale: I18n.locale)
      return "" unless presentation

      sections = []
      if (current = presentation[:current])
        items_html = current[:entries].map do |item|
          entry_no_refund_html = if item[:no_refund_notice].present?
            %(<div style="color: #9a3412; margin: 4px 0 0; font-size: 12px;">#{h(age_policy_notice(item[:no_refund_notice]))}</div>)
          else
            ""
          end
          %(<li style="margin: 0 0 6px;">#{h(item[:label])}#{entry_no_refund_html}</li>)
        end.join
        photo_id_html = current[:photo_id_notice].present? ? %(<p style="color: #7c2d12; margin: 8px 0 0; font-size: 13px;">#{h(age_policy_notice(current[:photo_id_notice]))}</p>) : ""
        no_refund_html = current[:no_refund_notice].present? ? %(<p style="color: #9a3412; margin: 8px 0 0; font-size: 13px;">#{h(age_policy_notice(current[:no_refund_notice]))}</p>) : ""
        sections << <<~HTML
          <div style="background: #fff7ed; border: 1px solid #fed7aa; border-radius: 10px; padding: 16px; margin-bottom: 24px;">
            <p style="color: #9a3412; font-weight: 700; margin: 0 0 8px; font-size: 14px;">#{h(current[:heading])}</p>
            <ul style="color: #7c2d12; margin: 0; padding-left: 18px; font-size: 14px;">#{items_html}</ul>
            #{photo_id_html}
            #{no_refund_html}
          </div>
        HTML
      end

      if (historical = presentation[:historical])
        items_html = historical[:entries].map do |label|
          %(<li style="margin: 0 0 4px;">#{h(label)}</li>)
        end.join
        note_html = historical[:note].present? ? %(<p style="color: #6b7280; margin: 8px 0 0; font-size: 13px;">#{h(historical[:note])}</p>) : ""
        sections << <<~HTML
          <div style="background: #f9fafb; border: 1px solid #e5e7eb; border-radius: 10px; padding: 16px; margin-bottom: 24px;">
            <p style="color: #374151; font-weight: 700; margin: 0 0 8px; font-size: 14px;">#{h(historical[:heading])}</p>
            <ul style="color: #4b5563; margin: 0; padding-left: 18px; font-size: 14px;">#{items_html}</ul>
            #{note_html}
          </div>
        HTML
      end

      sections.join
    end

    def age_disclosure_lines_html(disclosure)
      return "" unless disclosure

      all_no_refund = disclosure[:no_refund_disclosed] == true && disclosure[:no_refund_notice].present?
      blocks = if !disclosure[:is_pass] && disclosure[:summary_badge].present?
        [%(<p style="color: #9a3412; font-weight: 600; margin: 8px 0 0; font-size: 14px;">#{h(disclosure[:summary_badge])}</p>)]
      elsif disclosure[:entries].is_a?(Array)
        seen = Set.new
        disclosure[:entries].filter_map do |entry|
          label = AgeRestrictions::Presenter.entry_label(entry, locale: I18n.locale)
          next unless label

          entry_no_refund = if !all_no_refund && entry[:no_refund_disclosed] == true && entry[:no_refund_notice].present?
            entry[:no_refund_notice]
          end
          key = [label, entry_no_refund]
          next if seen.include?(key)
          seen << key

          html = %(<p style="color: #9a3412; font-weight: 600; margin: 8px 0 0; font-size: 14px;">#{h(label)}</p>)
          if entry_no_refund.present?
            html += %(<p style="color: #9a3412; margin: 4px 0 0; font-size: 12px;">#{h(age_policy_notice(entry_no_refund))}</p>)
          end
          html
        end
      else
        badge = disclosure[:badge]
        badge.present? ? [%(<p style="color: #9a3412; font-weight: 600; margin: 8px 0 0; font-size: 14px;">#{h(badge)}</p>)] : []
      end
      return "" if blocks.empty?

      if all_no_refund
        blocks << %(<p style="color: #9a3412; margin: 4px 0 0; font-size: 12px;">#{h(age_policy_notice(disclosure[:no_refund_notice]))}</p>)
      end
      blocks.join
    end

    # The standard photo ID and no-refund notices read in the email language.
    # Any other stored notice is shown exactly as recorded.
    def age_policy_notice(text)
      key = AGE_POLICY_NOTICE_KEYS[text]
      key ? t(key) : text
    end

    def h(value)
      ERB::Util.html_escape(value.to_s)
    end

    def safe_subject(value)
      value.to_s.gsub(/[\r\n]+/, " ").strip.first(240)
    end
  end
end

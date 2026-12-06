# frozen_string_literal: true

require "timeout"

class MessageDeliveryJob < ApplicationJob
  queue_as { MessageDelivery.find_by(id: arguments.first)&.bulk_marketing? ? :marketing : :emails }

  class UnknownProviderResult < StandardError; end
  class ReplayExpired < StandardError; end

  retry_on StandardError, wait: :polynomially_longer, attempts: 5

  SEND_LEASE = 5.minutes
  PROVIDER_TIMEOUT = 30.seconds

  def perform(delivery_id)
    unless PROVIDER_TIMEOUT.positive? && PROVIDER_TIMEOUT < SEND_LEASE
      raise ArgumentError, "Email provider deadline must be shorter than the send lease"
    end
    delivery = MessageDelivery.find(delivery_id)
    # Pace before taking any domain lock or starting the bounded send lease.
    EmailRateSlot.dispatch! { nil } if delivery.bulk_marketing? && EmailService.configured? && !terminal?(delivery)
    lease_token = SecureRandom.uuid
    previously_unknown = nil
    outcome = with_delivery_lock(delivery) do
      if terminal?(delivery)
        mark_reminder_sent!(delivery) if delivery.sent? || delivery.delivered?
        next :done
      end
      if delivery.template == "fee_change_notice" &&
          !FeeChangeNotice.find(delivery.metadata.fetch("fee_change_notice_id")).effective_owner?
        delivery.update!(status: :cancelled, last_error: "Recipient is no longer an effective owner")
        AuditLogger.record!(action: "site_settings.fee_change_notice_skipped", auditable: delivery,
          metadata: { fee_change_notice_id: delivery.metadata.fetch("fee_change_notice_id"), reason: "owner_removed" })
        next :done
      end
      if delivery.send_lease_expires_at.present? && delivery.send_lease_expires_at > Time.current
        self.class.set(wait_until: delivery.send_lease_expires_at).perform_later(delivery.id)
        next :busy
      end
      if delivery.template == "door_payment_link" && !Commerce::OnlineDoorSale.link_available?(delivery.order)
        delivery.update!(status: :cancelled, last_error: "Door payment link is no longer active")
        next :done
      end
      if obsolete_reminder?(delivery)
        delivery.update!(status: :cancelled, last_error: "Reminder was cancelled or rescheduled")
        next :done
      end
      if obsolete_invitation?(delivery)
        delivery.update!(status: :cancelled, last_error: "Invitation was accepted, revoked, expired or resent")
        next :done
      end
      if obsolete_waiver_link?(delivery)
        delivery.update!(status: :cancelled, last_error: "Waiver signing link is no longer active")
        next :done
      end
      if obsolete_event_change?(delivery)
        delivery.update!(status: :cancelled, last_error: "This is not a material event change")
        next :done
      end
      if superseded_event_change?(delivery)
        delivery.update!(status: :cancelled, last_error: "A newer event change notice replaces this one")
        next :done
      end
      if delivery.template == "pass_event_change" && unattempted_event_change?(delivery) &&
          !resolve_pass_event_change!(delivery)
        delivery.update!(status: :cancelled, last_error: "Recipient no longer holds an eligible pass for this event")
        next :done
      end
      if withdrawn_event_update?(delivery)
        delivery.update!(status: :cancelled, last_error: "The update was removed or event sales are suspended")
        next :done
      end
      if obsolete_event_notice_recipient?(delivery)
        delivery.update!(status: :cancelled, last_error: "Recipient no longer has an eligible order or ticket for this event")
        next :done
      end
      if reversed_event_change?(delivery)
        delivery.update!(status: :cancelled, last_error: "The event change was reversed before this notice was sent")
        next :done
      end
      if obsolete_waitlist?(delivery)
        delivery.update!(status: :cancelled, last_error: "Waitlist request or offer is no longer active")
        next :done
      end
      if (closed_reason = waitlist_offer_closed_reason(delivery))
        release_closed_waitlist_offer!(delivery, reason: closed_reason)
        next :done
      end
      if waitlist_delivery?(delivery) && !delivery.event&.publicly_visible?
        delivery.update!(status: :cancelled, last_error: "Event is no longer public")
        next :done
      end
      if delivery.template != "privacy_request_confirmation" && PrivacyEmailSuppression.for?(delivery.recipient)
        delivery.update!(status: :suppressed, suppressed_at: Time.current, last_error: "Privacy deletion suppression")
        next :done
      end
      if delivery.undeliverable_recipient?
        delivery.update!(status: :cancelled, last_error: "Recipient address is a reserved placeholder")
        next :done
      end
      if %w[order_confirmation fulfillment_resend ticket_delivery order_recovery].include?(delivery.template) &&
          delivery.order&.roster_confirmation_held?
        delivery.update!(status: :cancelled, last_error: "Roster order confirmation is currently held")
        next :done
      end
      if delivery.promotional? && delivery.event.nil? && !%w[audience_mailing audience_test].include?(delivery.template) && delivery.attempts.positive?
        if delivery.provider == "resend" && delivery.outbound_wire_body.blank?
          raise MessageWirePayload::Unavailable, "The frozen legacy payload is unavailable; reconcile before rendering"
        end
        raise MessageWirePayload::Unavailable, "Legacy promotional delivery lacks organizer consent context; reconcile before replay"
      end
      if delivery.marketing_unsubscribed?
        delivery.update!(status: :suppressed, suppressed_at: Time.current, last_error: "Recipient unsubscribed from this organizer")
        next :done
      end
      if delivery.requires_marketing_consent? && delivery.event &&
          !MarketingConsent.opted_in?(organization: delivery.event.organization, email: delivery.recipient)
        delivery.update!(status: :suppressed, suppressed_at: Time.current, last_error: "Recipient has not opted in")
        next :done
      end
      if delivery.suppressed_recipient?
        delivery.update!(status: :suppressed, suppressed_at: Time.current,
          last_error: "Recipient has a prior hard bounce, applicable complaint, or provider suppression")
        next :done
      end
      if waitlist_delivery?(delivery) && delivery.outbound_payload.blank?
        organization = delivery.event.organization.reload
        delivery.update!(metadata: delivery.metadata.merge("mailing_address" => organization.marketing_mailing_address,
          "organizer_name" => organization.name))
      end
      if delivery.promotional? && !current_marketing_address?(delivery)
        delivery.update!(status: :suppressed, suppressed_at: Time.current,
          last_error: "Promotional send blocked by missing mailing address")
        next :done
      end
      raise ReplayExpired, "Provider result requires reconciliation before replay" if delivery.provider_replay_expired?

      previously_unknown = delivery.provider_outcome_unknown? ||
        (delivery.provider == "resend" && delivery.provider_attempted_at.nil? && delivery.attempts.positive?)
      available = EmailService.configured?
      frozen_request = delivery.outbound_payload.present? || delivery.provider_attempted_at.present? || previously_unknown ||
        (%w[resend simulated].include?(delivery.provider) && delivery.attempts.positive?)
      real_provider = frozen_request ? delivery.provider == "resend" : available
      if (real_provider && !available) || (!real_provider && Rails.env.production?)
        raise EmailService::ProviderDisabled, "The original email transport is unavailable; reconcile before retrying"
      end
      if real_provider && (delivery.transport_context_digest.present? || delivery.provider_attempted_at.present? || previously_unknown)
        EmailService.verify_transport_context!(delivery)
      end
      if real_provider && delivery.outbound_payload.blank? &&
          (delivery.provider_attempted_at.present? || (delivery.provider == "resend" && delivery.attempts.positive?))
        raise MessageWirePayload::Unavailable, "The frozen legacy payload is unavailable; reconcile before rendering"
      end
      if delivery.promotional? && delivery.event.nil? && !%w[audience_mailing audience_test].include?(delivery.template)
        if delivery.attempts.positive?
          raise MessageWirePayload::Unavailable, "Legacy promotional delivery lacks organizer consent context; reconcile before replay"
        end
        delivery.update!(status: :suppressed, suppressed_at: Time.current,
          last_error: "Promotional delivery is missing its organizer event")
        next :done
      end
      payload = delivery.outbound_payload.presence || EmailService.prepare_delivery_payload(delivery)
      wire = real_provider ? MessageWirePayload.prepare(delivery, payload) : {}
      delivery.update!(outbound_payload: payload, payload_digest: Digest::SHA256.hexdigest(JSON.generate(payload.sort.to_h)),
        **wire,
        transport_context_digest: real_provider ? (delivery.transport_context_digest || EmailService.transport_context_digest) : nil,
        provider: real_provider ? "resend" : "simulated", attempts: delivery.attempts + 1, status: :queued, last_error: nil,
        provider_attempted_at: real_provider ? (delivery.provider_attempted_at || Time.current) : nil,
        provider_outcome_unknown: real_provider, send_lease_token: lease_token,
        send_lease_expires_at: SEND_LEASE.from_now)
      :send
    end
    unless outcome == :send
      if outcome == :done
        WaitlistDelivery.reconcile_failure!(delivery)
        MessageProviderEventProcessor.reconcile_for!(delivery)
      end
      return
    end

    if delivery.template != "privacy_request_confirmation" && PrivacyEmailSuppression.for?(delivery.recipient)
      with_delivery_lock(delivery) do
        delivery.update!(status: :suppressed, suppressed_at: Time.current,
          provider_outcome_unknown: previously_unknown, send_lease_token: nil, send_lease_expires_at: nil,
          last_error: "Privacy deletion suppression")
      end
      WaitlistDelivery.reconcile_failure!(delivery)
      return
    end
    if withdrawn_event_update?(delivery)
      with_delivery_lock(delivery) do
        delivery.update!(status: :cancelled, last_error: "The update was removed or event sales are suspended",
          provider_outcome_unknown: previously_unknown, send_lease_token: nil, send_lease_expires_at: nil)
      end
      return
    end

    if obsolete_waitlist?(delivery)
      with_delivery_lock(delivery) do
        delivery.update!(status: :cancelled, last_error: "Waitlist request or offer is no longer active",
          provider_outcome_unknown: previously_unknown, send_lease_token: nil, send_lease_expires_at: nil)
      end
      return
    end

    if obsolete_waiver_link?(delivery)
      with_delivery_lock(delivery) do
        delivery.update!(status: :cancelled, last_error: "Waiver signing link is no longer active",
          provider_outcome_unknown: previously_unknown, send_lease_token: nil, send_lease_expires_at: nil)
      end
      return
    end

    if delivery.suppressed_recipient? || (delivery.promotional? &&
        (delivery.event || delivery.audience_mailing) &&
        (delivery.marketing_unsubscribed? ||
          (delivery.requires_marketing_consent? &&
            !MarketingConsent.opted_in?(organization: delivery.event.organization, email: delivery.recipient)) ||
          !current_marketing_address?(delivery)))
      with_delivery_lock(delivery) do
        delivery.update!(status: :suppressed, suppressed_at: Time.current,
          provider_outcome_unknown: previously_unknown, send_lease_token: nil, send_lease_expires_at: nil,
          last_error: "Send blocked by applicable unsubscribe, provider suppression, or missing mailing address")
      end
      WaitlistDelivery.reconcile_failure!(delivery)
      return
    end

    if delivery.template == "fee_change_notice" &&
        !FeeChangeNotice.find(delivery.metadata.fetch("fee_change_notice_id")).effective_owner?
      delivery.with_lock do
        delivery.update!(status: :cancelled, last_error: "Recipient is no longer an effective owner",
          send_lease_token: nil, send_lease_expires_at: nil, provider_outcome_unknown: false)
        AuditLogger.record!(action: "site_settings.fee_change_notice_skipped", auditable: delivery,
          metadata: { fee_change_notice_id: delivery.metadata.fetch("fee_change_notice_id"), reason: "owner_removed" })
      end
      return
    end

    if delivery.template == "waitlist_offer"
      # Final locked sales/offer gate immediately before the provider call
      # (docs/LOCKING.md): runs under WaitlistLocks.for_delivery after all
      # suppression and mailing-address checks, releasing the DB lock before HTTP.
      cancelled = with_delivery_lock(delivery) do
        next true if terminal?(delivery)
        unless delivery.send_lease_token == lease_token
          raise UnknownProviderResult, "Provider request lease changed; reconcile acceptance before replay"
        end
        if obsolete_waitlist?(delivery)
          delivery.update!(status: :cancelled, last_error: "Waitlist request or offer is no longer active",
            provider_outcome_unknown: previously_unknown, send_lease_token: nil, send_lease_expires_at: nil)
          next true
        end
        if (reason = waitlist_offer_closed_reason(delivery))
          release_closed_waitlist_offer!(delivery, reason: reason, clear_lease: true, previously_unknown: previously_unknown)
          next true
        end
        unless delivery.event&.reload&.publicly_visible?
          release_closed_waitlist_offer!(delivery, reason: "Event is no longer public", clear_lease: true,
            previously_unknown: previously_unknown)
          next true
        end

        false
      end
      return if cancelled
    end

    # Lease, payload and unknown marker are durable before any network activity.
    # This works with transaction-pooled PostgreSQL, without session affinity.
    response = dispatch_with_campaign_authorization(delivery, previously_unknown) do
      Timeout.timeout(PROVIDER_TIMEOUT) { EmailService.send_delivery_payload(delivery) }
    end
    return if response == :authorization_cancelled
    simulated = response.is_a?(Hash) && (response[:simulated] || response["simulated"])
    id = response[:id] || response["id"] if response.respond_to?(:[])
    if delivery.provider == "resend" && (simulated || !id.is_a?(String) || id.blank?)
      raise UnknownProviderResult, "Email provider acceptance did not include a message ID"
    end
    with_delivery_lock(delivery) do
      unless delivery.send_lease_token == lease_token
        raise UnknownProviderResult, "Provider request lease changed; reconcile acceptance before replay"
      end
      delivery.update!(status: :sent, provider_id: id, sent_at: Time.current,
        failed_at: nil, last_error: nil, provider_outcome_unknown: false,
        send_lease_token: nil, send_lease_expires_at: nil)
      mark_reminder_sent!(delivery)
    end
    MessageProviderEventProcessor.reconcile_for!(delivery)
  rescue StandardError => error
    EmailRateSlot.backoff! if delivery&.bulk_marketing? && error.is_a?(Resend::Error::RateLimitExceededError)
    with_delivery_lock(delivery) do
      if !terminal?(delivery) && (delivery.send_lease_token.nil? || delivery.send_lease_token == lease_token)
        # A definite rejection can clear uncertainty only if no older attempt
        # was already unknown. Never reinterpret an earlier lost response.
        unknown = delivery.provider_outcome_unknown?
        unknown = false if !previously_unknown && known_rejection?(error)
        invalid_recipient = MessageAddressFailure.synchronous?(error)
        delivery.update!(status: invalid_recipient ? :suppressed : :failed,
          failed_at: invalid_recipient ? nil : Time.current,
          suppressed_at: invalid_recipient ? Time.current : delivery.suppressed_at,
          provider_outcome_unknown: unknown, last_error: "#{error.class}: #{error.message}".first(1000),
          metadata: invalid_recipient ? delivery.metadata.merge("provider_address_invalid" => true) : delivery.metadata,
          reconciled_at: nil,
          send_lease_token: nil, send_lease_expires_at: nil)
      end
    end if delivery
    WaitlistDelivery.reconcile_failure!(delivery) if delivery
    Sentry.capture_exception(error, extra: { message_delivery_id: delivery_id })
    raise
  end

  private

  # Authorization is checked after pacing, in a short transaction. Revocation
  # after this check cannot withdraw an in-flight provider request. Never hold
  # an organizer lock across HTTP; the durable lease/key govern retries.
  def dispatch_with_campaign_authorization(delivery, previously_unknown)
    return yield unless delivery.template == "communication_campaign"

    organization = delivery.event&.organization
    authorized = organization&.with_lock do
      delivery.reload
      sender = delivery.requested_by
      sender && OrganizationAuthorization.allowed?(user: sender, organization: organization,
        permission: :manage_marketing, event: delivery.event)
    end
    return yield if authorized

    delivery.with_lock do
      delivery.update!(status: :cancelled, last_error: CommunicationCampaign::DELIVERY_AUTHORIZATION_ERROR,
        provider_outcome_unknown: previously_unknown, send_lease_token: nil, send_lease_expires_at: nil)
    end
    delivery.communication_campaign&.with_lock do
      campaign = delivery.communication_campaign
      campaign.fail_authorization!(preserve_state: campaign.draft? || campaign.scheduled? || campaign.cancelled?)
    end
    :authorization_cancelled
  end

  def with_delivery_lock(delivery, &block)
    WaitlistLocks.for_delivery(delivery, &block)
  end

  def waitlist_delivery?(delivery)
    %w[waitlist_notification waitlist_offer].include?(delivery.template)
  end

  def obsolete_waitlist?(delivery)
    return false unless waitlist_delivery?(delivery)

    if delivery.template == "waitlist_offer"
      offer = WaitlistOffer.find_by(id: delivery.metadata["waitlist_offer_id"])
      offer.nil? || !offer.active? || offer.order_id.present?
    else
      entry = WaitlistEntry.find_by(id: delivery.metadata["waitlist_entry_id"])
      return true if entry.nil? || !entry.notified?
      return entry.notified_at&.iso8601(6) != delivery.metadata["notified_at"] if delivery.metadata["notified_at"].present?

      entry.notified_at.nil? || delivery.created_at < entry.notified_at
    end
  end

  def waitlist_offer_closed_reason(delivery, at: Time.current)
    return nil unless delivery.template == "waitlist_offer"

    offer = WaitlistOffer.find_by(id: delivery.metadata["waitlist_offer_id"])
    return nil unless offer&.active?(at: at) && offer.order_id.nil?
    return "Event sales are closed" unless offer.event&.sales_open?(at: at)
    return "Ticket type is not currently on sale" unless offer.ticket_type&.on_sale?(at: at)

    nil
  end

  def release_closed_waitlist_offer!(delivery, reason:, clear_lease: false, previously_unknown: nil)
    attrs = { status: :cancelled, last_error: reason, reconciled_at: Time.current }
    if clear_lease
      attrs.merge!(provider_outcome_unknown: previously_unknown, send_lease_token: nil, send_lease_expires_at: nil)
    end
    delivery.update!(attrs)

    offer = WaitlistOffer.find_by(id: delivery.metadata["waitlist_offer_id"])
    return unless offer&.offered? && offer.order_id.nil?

    offer.update!(status: :cancelled, token_version: offer.token_version + 1, cancel_reason: reason)
    entry = offer.waitlist_entry
    entry.update!(status: :waiting, expires_at: nil, delivery_failure: reason) if entry&.offered?
  end

  def current_marketing_address?(delivery)
    if %w[audience_mailing audience_test].include?(delivery.template)
      mailing = delivery.audience_mailing
      return false if mailing && %w[blocked cancelled].include?(mailing.status)

      return mailing&.authorized? && mailing.address.present? && mailing.address == delivery.metadata["mailing_address"] &&
        mailing.sender_name == delivery.metadata["organizer_name"]
    end
    organization = Organization.find_by(id: delivery.event&.organization_id)
    organization&.marketing_postal_address_ready? && (PublicSiteUrl.api.present? || Rails.env.local?) &&
      delivery.metadata["mailing_address"] == organization.marketing_mailing_address &&
      delivery.metadata["organizer_name"] == organization.name
  end

  def known_rejection?(error)
    error.is_a?(Resend::Error::InvalidRequestError) || error.is_a?(Resend::Error::NotFoundError) ||
      error.is_a?(Resend::Error::RateLimitExceededError) ||
      error.is_a?(EmailService::ProviderDisabled)
  end

  def terminal?(delivery)
    delivery.provider_id.present? || delivery.sent? || delivery.delivered? || delivery.bounced? ||
      delivery.complained? || delivery.suppressed? || delivery.cancelled?
  end

  def obsolete_reminder?(delivery)
    return false unless delivery.template == "event_reminder"

    reminder = EventReminder.find_by(id: delivery.metadata["event_reminder_id"])
    scheduled_for = delivery.metadata["scheduled_for"]
    reminder.nil? || !reminder.pending? || scheduled_for.blank? || reminder.remind_at.iso8601(6) != scheduled_for
  end

  # An unsent invitation email whose link is no longer the current one must
  # never go out: a newer email (or no email) replaces it.
  def obsolete_invitation?(delivery)
    return false if delivery.outbound_payload.present?

    invitation, open = case delivery.template
    when "organization_invitation"
      membership = delivery.organization_membership
      [membership, membership&.status_invited? && membership.invitation_open?]
    when "platform_invitation"
      record = delivery.platform_invitation
      [record, record&.display_status == "pending"]
    else
      return false
    end
    !open || invitation.invitation_version != delivery.metadata["invitation_version"].to_i
  end

  def obsolete_event_change?(delivery)
    return false unless %w[event_change pass_event_change].include?(delivery.template)

    change = EventChange.find_by(id: delivery.metadata["event_change_id"])
    return true if !change || !EventChange::TYPES.include?(change.change_type)

    if delivery.template == "pass_event_change"
      change.event_id != delivery.event_id
    else
      change.event_id != delivery.order&.event_id
    end
  end

  def withdrawn_event_update?(delivery)
    return false unless delivery.template == "event_update"

    EventUpdate.where(id: delivery.metadata["event_update_id"], body: EventUpdate::REDACTED_BODY).exists? ||
      delivery.event&.reload&.sales_suspended?
  end

  def obsolete_event_notice_recipient?(delivery)
    return false unless delivery.attempts.zero? && delivery.outbound_payload.blank? && delivery.provider_attempted_at.nil?

    email = delivery.recipient
    case delivery.template
    when "event_update"
      update = EventUpdate.find_by(id: delivery.metadata["event_update_id"], event_id: delivery.event_id)
      !update || !EventNotices::Recipients.new(update.event, cutoff: update.created_at, recipient: email, broadcast: true).call.key?(email)
    when "event_change"
      audience = delivery.metadata["audience"]
      # Old buyer deliveries are keyed per order and lack an audience.
      return false unless %w[buyer holder].include?(audience)

      change = EventChange.find(delivery.metadata.fetch("event_change_id"))
      key = audience == "buyer" ? EventNotices::Recipients.buyer_key(delivery.order_id) : email
      target = EventNotices::Recipients.new(change.event, cancellation: change.change_type == "cancelled",
        cutoff: change.occurred_at, recipient: email).call[key]
      return true unless target && target.audience == audience

      if delivery.order_id != target.order.id || delivery.ticket_id != target.ticket&.id
        delivery.update!(order: target.order, ticket: target.ticket)
      end
      false
    else
      false
    end
  end

  # Never withdraw a notice once a provider attempt may have happened.
  def unattempted_event_change?(delivery)
    %w[event_change pass_event_change].include?(delivery.template) && delivery.attempts.zero? &&
      delivery.outbound_payload.blank? && delivery.provider_attempted_at.nil?
  end

  def superseded_event_change?(delivery)
    return false unless unattempted_event_change?(delivery)

    EventChange.find_by(id: delivery.metadata["event_change_id"])&.superseded_notice? || false
  end

  # A burst of edits that leaves this recipient's event as it was (for
  # example a start moved and put back) has nothing to tell them.
  def reversed_event_change?(delivery)
    return false unless unattempted_event_change?(delivery)

    change = EventChange.find_by(id: delivery.metadata["event_change_id"])
    change.present? && !change.notice_needed?(delivery.order)
  end

  # A deduplicated pass_event_change delivery may have been scoped to an order
  # that was refunded/cancelled or blocked during the coalescing window. Rebind
  # it to another remaining eligible order/ticket for the same recipient and
  # audience when one exists; cancel only when no eligible pass remains.
  # Already-attempted payloads keep their replay behavior untouched.
  def resolve_pass_event_change!(delivery)
    change = EventChange.find_by(id: delivery.metadata["event_change_id"])
    return false unless change

    target = EmailService.resolve_pass_event_change_target(delivery, change)
    return false unless target

    target_order = target.fetch(:order)
    target_ticket = target[:ticket]
    if delivery.order_id != target_order.id || delivery.ticket_id != target_ticket&.id ||
        delivery.metadata["pass_event_id"] != target_order.event_id
      delivery.update!(
        order: target_order,
        ticket: target_ticket,
        metadata: delivery.metadata.merge("pass_event_id" => target_order.event_id)
      )
    end
    true
  end

  def obsolete_waiver_link?(delivery)
    return false unless %w[waiver_sign_link waiver_reminder].include?(delivery.template)

    link_id = delivery.metadata["waiver_signing_link_id"]
    link = WaiverSigningLink.includes(:order, :ticket).find_by(id: link_id)
    return true if link.nil? || !link.active?

    ticket = link.ticket
    order = link.order
    return true if ticket.nil? || order.nil?
    return true if ticket.cancelled? || ticket.transferred?
    return true if link.holder_generation != ticket.waiver_generation
    return true if order.cancelled? || order.refunded? || order.expired?

    Waivers::TicketStatus.for(ticket, pass_admission_number: link.pass_admission_number, include_active_link: false).waiver_signed?
  end

  def mark_reminder_sent!(delivery)
    return unless delivery.template == "event_reminder"

    reminder = EventReminder.find_by(id: delivery.metadata["event_reminder_id"])
    return unless reminder&.pending?
    return unless reminder.remind_at.iso8601(6) == delivery.metadata["scheduled_for"]

    reminder.update!(status: :sent, sent_at: delivery.sent_at || Time.current)
  end
end

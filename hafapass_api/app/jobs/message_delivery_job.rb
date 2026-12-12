# frozen_string_literal: true

require "cgi"
require "timeout"

class MessageDeliveryJob < ApplicationJob
  queue_as { MessageDelivery.find_by(id: arguments.first)&.paced_bulk? ? :marketing : :emails }

  class UnknownProviderResult < StandardError; end
  class ReplayExpired < StandardError; end

  MAX_RETRY_ATTEMPTS = 5
  MAX_INLINE_PACE_WAIT = 5.seconds
  MAX_INLINE_MARKETING_WAIT = 300.seconds
  MAX_PACE_PASSES = 3
  GUEST_ACCESS_REFRESH_BUFFER = 1.day

  rescue_from StandardError do |error|
    attempts_used = executions_for([StandardError])
    if attempts_used < MAX_RETRY_ATTEMPTS
      wait_seconds = compute_retry_wait(executions: attempts_used)
      retry_job(wait: wait_seconds.to_f.seconds, error: error)
    else
      instrument :retry_stopped, error: error
      run_after_discard_procs(error)
      raise error
    end
  end

  # Timeouts and 429s share the StandardError budget so alternating failures
  # still stop at MAX_RETRY_ATTEMPTS; only the delay differs per error type.
  rescue_from Resend::Error::RateLimitExceededError do |error|
    attempts_used = executions_for([StandardError])
    if attempts_used < MAX_RETRY_ATTEMPTS
      wait_seconds = compute_rate_limit_retry_wait(error, executions: attempts_used)
      retry_job(wait: wait_seconds.to_f.seconds, error: error)
    else
      instrument :retry_stopped, error: error
      run_after_discard_procs(error)
      raise error
    end
  end

  SEND_LEASE = 5.minutes
  PROVIDER_TIMEOUT = 30.seconds
  GUEST_ORDER_LINK_TEMPLATES = %w[
    order_confirmation
    fulfillment_resend
    order_recovery
    event_change
    pass_event_change
    age_restriction_notice
    pass_age_restriction_notice
    event_reminder
    ticket_reminder
  ].freeze
  GUEST_ORDER_URL_PATTERN = %r{/orders/(\d+)/confirmation#guest_token=([^"&'\s<>]+)}

  class << self
    def template_eligibility_predicates
      @template_eligibility_predicates ||= {}
    end

    # Per-template live eligibility hook consumed before preparation and again
    # under lock right before provider transport on every dispatch and retry.
    # Predicates accept (delivery) or (delivery, phase:) and return:
    #   true / nil / { allowed: true } -> eligible
    #   false / { allowed: false, reason: "...", status: :cancelled | :suppressed } -> blocked
    def register_template_eligibility(template, predicate = nil, &block)
      handler = predicate || block
      raise ArgumentError, "A callable eligibility predicate is required" unless handler.respond_to?(:call)

      template_eligibility_predicates[template.to_s] = handler
    end

    def unregister_template_eligibility(template)
      @template_eligibility_predicates = template_eligibility_predicates.except(template.to_s)
    end

    def evaluate_template_eligibility(delivery, phase: :prepare)
      predicate = template_eligibility_predicates[delivery.template.to_s]
      return { allowed: true } unless predicate

      arity = predicate.respond_to?(:arity) ? predicate.arity : predicate.method(:call).arity
      result = arity == 1 ? predicate.call(delivery) : predicate.call(delivery, phase: phase)
      normalize_template_eligibility(result)
    end

    def terminal?(delivery)
      delivery.provider_id.present? || delivery.sent? || delivery.delivered? || delivery.bounced? ||
        delivery.complained? || delivery.suppressed? || delivery.cancelled? || delivery.superseded?
    end

    def evaluate_live_dispatch_gate(delivery)
      new.send(:evaluate_dispatch_gate, delivery)
    end

    def apply_blocked_dispatch!(delivery, blocked, previously_unknown:, clear_lease:)
      job = new
      if blocked[:pause_for_kill_switch]
        job.send(:pause_delivery_for_kill_switch!, delivery,
          previously_unknown: previously_unknown, clear_lease: clear_lease)
      elsif blocked[:waitlist_offer_close]
        job.send(:release_closed_waitlist_offer!, delivery, reason: blocked[:reason],
          clear_lease: clear_lease, previously_unknown: previously_unknown)
      else
        job.send(:block_delivery!, delivery, status: blocked[:status], reason: blocked[:reason],
          previously_unknown: previously_unknown, clear_lease: clear_lease)
        blocked[:after_block]&.call(delivery)
      end
    end

    # Shared short authorization boundary for campaign deliveries (job and direct
    # dispatch). Takes a short organization lock to recheck manage_marketing and
    # lease ownership, releasing it before delivery locks or provider HTTP I/O.
    def authorize_campaign_dispatch!(delivery, lease_token:, previously_unknown:, expected_attempts: nil)
      return :authorized unless delivery.template == "communication_campaign"

      organization = delivery.event&.organization
      lease_lost = false
      replay_blocked_reason = nil
      authorized = organization&.with_lock do
        delivery.reload
        if delivery.content_replay_blocked?
          replay_blocked_reason = delivery.content_replay_block_reason
          next false
        end
        if lease_token.present? &&
            (delivery.send_lease_token != lease_token || !delivery.active_send_lease? ||
              terminal?(delivery) || (expected_attempts.present? && delivery.attempts != expected_attempts))
          lease_lost = true
          next false
        end
        sender = delivery.requested_by
        sender && OrganizationAuthorization.allowed?(user: sender, organization: organization,
          permission: :manage_marketing, event: delivery.event)
      end
      if replay_blocked_reason.present?
        raise MessageWirePayload::Unavailable,
          "Prepared email content cannot be replayed after #{replay_blocked_reason}"
      end
      if lease_lost
        raise UnknownProviderResult, "Provider request lease changed; reconcile acceptance before replay"
      end
      return :authorized if authorized

      delivery.with_lock do
        if lease_token.present? &&
            (delivery.send_lease_token != lease_token ||
              (expected_attempts.present? && delivery.attempts != expected_attempts))
          raise UnknownProviderResult, "Provider request lease changed; reconcile acceptance before replay"
        end
        next if terminal?(delivery)

        effective_unknown = previously_unknown.nil? ? delivery.unconfirmed_provider_result? : (previously_unknown == true)
        now = Time.current
        attrs = {
          status: :cancelled,
          last_error: CommunicationCampaign::DELIVERY_AUTHORIZATION_ERROR,
          provider_outcome_unknown: effective_unknown,
          send_lease_token: nil,
          send_lease_expires_at: nil
        }
        attrs[:replay_requested_at] = nil unless effective_unknown
        delivery.update_with_finalization!(attrs, now: now)
      end
      delivery.communication_campaign&.with_lock do
        campaign = delivery.communication_campaign
        campaign.fail_authorization!(preserve_state: campaign.draft? || campaign.scheduled? || campaign.cancelled?)
      end
      :authorization_cancelled
    end

    private

    def normalize_template_eligibility(result)
      return { allowed: true } if result.nil? || result == true
      return { allowed: false, status: :cancelled, reason: "Delivery is no longer eligible" } if result == false

      if result.is_a?(Hash)
        allowed = result.key?(:allowed) ? result[:allowed] : result["allowed"]
        return { allowed: true } if allowed

        raw_status = (result[:status] || result["status"]).to_s
        status = raw_status == "suppressed" ? :suppressed : :cancelled
        reason = (result[:reason] || result["reason"]).to_s.presence || "Delivery is no longer eligible"
        return { allowed: false, status: status, reason: reason }
      end

      raise ArgumentError, "Unsupported template eligibility result: #{result.class}"
    end
  end

  def perform(delivery_id)
    unless PROVIDER_TIMEOUT.positive? && PROVIDER_TIMEOUT < SEND_LEASE
      raise ArgumentError, "Email provider deadline must be shorter than the send lease"
    end
    delivery = MessageDelivery.find(delivery_id)
    @current_delivery = delivery
    delivery.dispatch_current_job_ids = { current_active_job_id: job_id, current_provider_job_id: provider_job_id }
    delivery.dispatch_provider_io_started = false
    # Pace before taking any domain lock or starting the bounded send lease.
    paced_transport = false
    if delivery.bulk_marketing? && EmailService.configured? && !terminal?(delivery)
      # A long 429 cooldown or backlog defers instead of parking a shared bulk
      # worker thread in an inline sleep.
      if (resume_at = EmailRateSlot.dispatch_or_defer!(max_wait: MAX_INLINE_MARKETING_WAIT))
        self.class.set(wait_until: resume_at).perform_later(delivery.id)
        return
      end
    elsif delivery.bulk_transactional? && !terminal?(delivery)
      if bulk_roster_mail_paused?(delivery)
        log_bulk_mail_release_paused(delivery, stage: :pre_lock)
        return
      end
      if EmailService.configured?
        return if pace_bulk_transactional_before_lock(delivery) == :deferred

        paced_transport = true
      end
    elsif ticket_reminder_paused?(delivery) && !terminal?(delivery)
      log_ticket_reminder_paused(delivery, stage: :pre_lock)
      return
    end
    ensure_guest_order_access_before_lock!(delivery)
    lease_token = SecureRandom.uuid
    previously_unknown = nil
    lease_claimed = false
    expected_attempts = nil
    outcome = with_delivery_lock(delivery) do
      if terminal?(delivery)
        mark_reminder_sent!(delivery) if delivery.sent? || delivery.delivered?
        next :done
      end
      previously_unknown = delivery.unconfirmed_provider_result?
      if delivery.content_replay_blocked?
        block_delivery!(delivery, status: :cancelled,
          reason: "Prepared email content cannot be replayed after #{delivery.content_replay_block_reason}",
          previously_unknown: previously_unknown, clear_lease: false)
        next :done
      end
      if delivery.content_finalized?
        block_delivery!(delivery, status: :cancelled,
          reason: "Delivery content is already finalized and cannot be replayed",
          previously_unknown: previously_unknown, clear_lease: false)
        next :done
      end
      if delivery.template == "fee_change_notice" &&
          !FeeChangeNotice.find(delivery.metadata.fetch("fee_change_notice_id")).effective_owner?
        block_delivery!(delivery, status: :cancelled, reason: "Recipient is no longer an effective owner",
          previously_unknown: previously_unknown, clear_lease: false)
        AuditLogger.record!(action: "site_settings.fee_change_notice_skipped", auditable: delivery,
          metadata: { fee_change_notice_id: delivery.metadata.fetch("fee_change_notice_id"), reason: "owner_removed" })
        next :done
      end
      if delivery.active_send_lease?
        self.class.set(wait_until: delivery.send_lease_expires_at).perform_later(delivery.id)
        next :busy
      end
      if delivery.template == "door_payment_link" && !Commerce::OnlineDoorSale.link_available?(delivery.order)
        block_delivery!(delivery, status: :cancelled, reason: "Door payment link is no longer active",
          previously_unknown: previously_unknown, clear_lease: false)
        next :done
      end
      if obsolete_reminder?(delivery)
        block_delivery!(delivery, status: :cancelled, reason: "Reminder was cancelled or rescheduled",
          previously_unknown: previously_unknown, clear_lease: false)
        next :done
      end
      if ticket_reminder_paused?(delivery)
        log_ticket_reminder_paused(delivery, stage: :prepare)
        next :paused
      end
      if (ticket_reminder_reason = obsolete_ticket_reminder_reason(delivery))
        block_delivery!(delivery, status: :cancelled, reason: ticket_reminder_reason,
          previously_unknown: previously_unknown, clear_lease: false)
        next :done
      end
      if obsolete_invitation?(delivery)
        block_delivery!(delivery, status: :cancelled, reason: "Invitation was accepted, revoked, expired or resent",
          previously_unknown: previously_unknown, clear_lease: false)
        next :done
      end
      if obsolete_ticket_transfer?(delivery)
        block_delivery!(delivery, status: :cancelled, reason: "Ticket transfer is no longer active or eligible",
          previously_unknown: previously_unknown, clear_lease: false)
        next :done
      end
      if obsolete_waiver_link?(delivery)
        block_delivery!(delivery, status: :cancelled, reason: "Waiver signing link is no longer active",
          previously_unknown: previously_unknown, clear_lease: false)
        next :done
      end
      if obsolete_platform_confirmation?(delivery)
        block_delivery!(delivery, status: :cancelled, reason: "Platform confirmation link is no longer active",
          previously_unknown: previously_unknown, clear_lease: false)
        next :done
      end
      if obsolete_order_recovery?(delivery)
        block_delivery!(delivery, status: :cancelled, reason: "Guest order recovery link is no longer active",
          previously_unknown: previously_unknown, clear_lease: false)
        next :done
      end
      if obsolete_guest_order_link?(delivery)
        block_delivery!(delivery, status: :cancelled, reason: "Guest order confirmation link is no longer active",
          previously_unknown: previously_unknown, clear_lease: false)
        next :done
      end
      if obsolete_privacy_request_confirmation?(delivery)
        block_delivery!(delivery, status: :cancelled, reason: "Privacy export link is no longer active",
          previously_unknown: previously_unknown, clear_lease: false)
        next :done
      end
      if obsolete_event_change?(delivery)
        block_delivery!(delivery, status: :cancelled, reason: "This is not a material event change",
          previously_unknown: previously_unknown, clear_lease: false)
        next :done
      end
      if superseded_event_change?(delivery)
        block_delivery!(delivery, status: :cancelled, reason: "A newer event change notice replaces this one",
          previously_unknown: previously_unknown, clear_lease: false)
        next :done
      end
      if delivery.template == "pass_event_change" && unattempted_event_change?(delivery) &&
          !resolve_pass_event_change!(delivery)
        block_delivery!(delivery, status: :cancelled, reason: "Recipient no longer holds an eligible pass for this event",
          previously_unknown: previously_unknown, clear_lease: false)
        next :done
      end
      if withdrawn_event_update?(delivery)
        block_delivery!(delivery, status: :cancelled, reason: "The update was removed or event sales are suspended",
          previously_unknown: previously_unknown, clear_lease: false)
        next :done
      end
      if obsolete_event_notice_recipient?(delivery)
        block_delivery!(delivery, status: :cancelled, reason: "Recipient no longer has an eligible order or ticket for this event",
          previously_unknown: previously_unknown, clear_lease: false)
        next :done
      end
      if reversed_event_change?(delivery)
        block_delivery!(delivery, status: :cancelled, reason: "The event change was reversed before this notice was sent",
          previously_unknown: previously_unknown, clear_lease: false)
        next :done
      end
      if obsolete_waitlist?(delivery)
        block_delivery!(delivery, status: :cancelled, reason: "Waitlist request or offer is no longer active",
          previously_unknown: previously_unknown, clear_lease: false)
        next :done
      end
      if (closed_reason = waitlist_offer_closed_reason(delivery))
        release_closed_waitlist_offer!(delivery, reason: closed_reason, previously_unknown: previously_unknown)
        next :done
      end
      if waitlist_delivery?(delivery) && !delivery.event&.publicly_visible?
        block_delivery!(delivery, status: :cancelled, reason: "Event is no longer public",
          previously_unknown: previously_unknown, clear_lease: false)
        next :done
      end
      template_eligibility = self.class.evaluate_template_eligibility(delivery, phase: :prepare)
      unless template_eligibility[:allowed]
        block_delivery!(delivery, status: template_eligibility[:status], reason: template_eligibility[:reason],
          previously_unknown: previously_unknown, clear_lease: false)
        next :done
      end
      if delivery.template != "privacy_request_confirmation" && PrivacyEmailSuppression.for?(delivery.recipient)
        block_delivery!(delivery, status: :suppressed, reason: "Privacy deletion suppression",
          previously_unknown: previously_unknown, clear_lease: false)
        next :done
      end
      if delivery.undeliverable_recipient?
        block_delivery!(delivery, status: :cancelled, reason: "Recipient address is a reserved placeholder",
          previously_unknown: previously_unknown, clear_lease: false)
        next :done
      end
      if (roster_reason = RosterImports::MailReleaser.delivery_ineligibility_reason(delivery))
        block_delivery!(delivery, status: :cancelled, reason: roster_reason,
          previously_unknown: previously_unknown, clear_lease: false)
        next :done
      end
      if delivery.template == "order_recovery" && delivery.order&.roster_confirmation_held?
        block_delivery!(delivery, status: :cancelled, reason: "Roster order confirmation is currently held",
          previously_unknown: previously_unknown, clear_lease: false)
        next :done
      end
      if bulk_roster_mail_paused?(delivery)
        log_bulk_mail_release_paused(delivery, stage: :prepare)
        next :paused
      end
      if delivery.promotional? && delivery.event.nil? && !%w[audience_mailing audience_test].include?(delivery.template) && delivery.attempts.positive?
        if delivery.provider == "resend" && !delivery.prepared_wire_present?
          raise MessageWirePayload::Unavailable, "The frozen legacy payload is unavailable; reconcile before rendering"
        end
        raise MessageWirePayload::Unavailable, "Legacy promotional delivery lacks organizer consent context; reconcile before replay"
      end
      if delivery.marketing_unsubscribed?
        block_delivery!(delivery, status: :suppressed, reason: "Recipient unsubscribed from this organizer",
          previously_unknown: previously_unknown, clear_lease: false)
        next :done
      end
      if delivery.requires_marketing_consent? && delivery.event &&
          !MarketingConsent.opted_in?(organization: delivery.event.organization, email: delivery.recipient)
        block_delivery!(delivery, status: :suppressed, reason: "Recipient has not opted in",
          previously_unknown: previously_unknown, clear_lease: false)
        next :done
      end
      if delivery.suppressed_recipient?
        block_delivery!(delivery, status: :suppressed,
          reason: "Recipient has a prior hard bounce, applicable complaint, or provider suppression",
          previously_unknown: previously_unknown, clear_lease: false)
        next :done
      end
      if waitlist_delivery?(delivery) && !delivery.prepared_payload_present?
        organization = delivery.event.organization.reload
        delivery.update!(metadata: delivery.metadata.merge("mailing_address" => organization.marketing_mailing_address,
          "organizer_name" => organization.name))
      end
      if delivery.promotional? && !current_marketing_address?(delivery)
        block_delivery!(delivery, status: :suppressed, reason: "Promotional send blocked by missing mailing address",
          previously_unknown: previously_unknown, clear_lease: false)
        next :done
      end
      raise ReplayExpired, "Provider result requires reconciliation before replay" if delivery.provider_replay_expired?

      available = EmailService.configured?
      frozen_request = delivery.prepared_request? || delivery.provider_attempted_at.present? || previously_unknown ||
        (%w[resend simulated].include?(delivery.provider) && delivery.attempts.positive?)
      real_provider = frozen_request ? delivery.provider == "resend" : available
      if (real_provider && !available) || (!real_provider && Rails.env.production?)
        raise EmailService::ProviderDisabled, "The original email transport is unavailable; reconcile before retrying"
      end
      if real_provider && (delivery.transport_context_digest.present? || delivery.provider_attempted_at.present? || previously_unknown)
        EmailService.verify_transport_context!(delivery)
      end
      if real_provider && !delivery.prepared_payload_present? &&
          (delivery.provider_attempted_at.present? || (delivery.provider == "resend" && delivery.attempts.positive?))
        raise MessageWirePayload::Unavailable, "The frozen legacy payload is unavailable; reconcile before rendering"
      end
      if delivery.promotional? && delivery.event.nil? && !%w[audience_mailing audience_test].include?(delivery.template)
        if delivery.attempts.positive?
          raise MessageWirePayload::Unavailable, "Legacy promotional delivery lacks organizer consent context; reconcile before replay"
        end
        block_delivery!(delivery, status: :suppressed, reason: "Promotional delivery is missing its organizer event",
          previously_unknown: previously_unknown, clear_lease: false)
        next :done
      end

      payload = if delivery.prepared_payload_present?
        delivery.effective_outbound_payload
      else
        begin
          delivery.rendering_under_delivery_lock = true
          EmailService.prepare_delivery_payload(delivery)
        ensure
          delivery.rendering_under_delivery_lock = false
        end
      end
      content_attrs = if real_provider
        if delivery.prepared_wire_present? || delivery.wire_body_digest.present?
          MessageWirePayload.verify!(delivery, payload)
          {}
        else
          prepared = MessageWirePayload.prepare(delivery, payload)
          delivery.prepared_payload_present? ? prepared.except(:outbound_payload, :encrypted_outbound_payload) : prepared
        end
      elsif delivery.prepared_payload_present?
        {}
      else
        delivery.prepared_content_attributes(payload: payload, wire_body: nil, wire_body_digest: nil)
      end

      payload_digest_value = if delivery.prepared_payload_present? && delivery.payload_digest.present?
        delivery.payload_digest
      else
        MessageWirePayload.payload_digest_for(payload)
      end

      delivery.dispatch_prior_attempt_state = { provider_attempted_at: delivery.provider_attempted_at }
      delivery.update!(
        **content_attrs,
        payload_digest: payload_digest_value,
        transport_context_digest: real_provider ? (delivery.transport_context_digest || EmailService.transport_context_digest) : nil,
        provider: real_provider ? "resend" : "simulated",
        attempts: delivery.attempts + 1,
        status: :queued,
        last_error: nil,
        provider_attempted_at: real_provider ? (previously_unknown ? (delivery.provider_attempted_at || Time.current) : Time.current) : nil,
        provider_outcome_unknown: real_provider,
        send_lease_token: lease_token,
        send_lease_expires_at: SEND_LEASE.from_now
      )
      lease_claimed = true
      expected_attempts = delivery.attempts
      :send
    end
    unless outcome == :send
      if outcome == :done
        WaitlistDelivery.reconcile_failure!(delivery)
        MessageProviderEventProcessor.reconcile_for!(delivery)
      end
      return
    end
    if paced_transport && space_paced_dispatch(delivery, lease_token: lease_token,
      expected_attempts: expected_attempts, previously_unknown: previously_unknown) == :deferred
      return
    end

    # Recheck live gates and verify lease ownership immediately before provider
    # I/O, releasing the delivery row lock before networking (docs/LOCKING.md).
    dispatch_ready = with_delivery_lock(delivery) do
      next false if terminal?(delivery)
      unless delivery.send_lease_token == lease_token && delivery.active_send_lease?
        raise UnknownProviderResult, "Provider request lease changed; reconcile acceptance before replay"
      end
      if delivery.content_replay_blocked?
        block_delivery!(delivery, status: :cancelled,
          reason: "Prepared email content cannot be replayed after #{delivery.content_replay_block_reason}",
          previously_unknown: previously_unknown, clear_lease: true)
        next false
      end
      if (blocked = evaluate_dispatch_gate(delivery))
        if blocked[:pause_for_kill_switch]
          pause_delivery_for_kill_switch!(delivery, previously_unknown: previously_unknown, clear_lease: true)
        elsif blocked[:waitlist_offer_close]
          release_closed_waitlist_offer!(delivery, reason: blocked[:reason], clear_lease: true,
            previously_unknown: previously_unknown)
        else
          block_delivery!(delivery, status: blocked[:status], reason: blocked[:reason],
            previously_unknown: previously_unknown, clear_lease: true)
          blocked[:after_block]&.call(delivery)
        end
        next false
      end

      true
    end
    unless dispatch_ready
      WaitlistDelivery.reconcile_failure!(delivery)
      MessageProviderEventProcessor.reconcile_for!(delivery)
      return
    end

    @current_lease_token = lease_token
    delivery.dispatch_previously_unknown = previously_unknown
    delivery.dispatch_expected_attempts = delivery.attempts
    # Lease, payload and unknown marker are durable before any network activity.
    # This works with transaction-pooled PostgreSQL, without session affinity.
    response = dispatch_with_campaign_authorization(delivery, previously_unknown) do
      EmailService.send_delivery_payload(delivery)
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
      now = Time.current
      delivery.update_with_finalization!(
        {
          status: :sent, provider_id: id, sent_at: now,
          failed_at: nil, last_error: nil, provider_outcome_unknown: false,
          send_lease_token: nil, send_lease_expires_at: nil,
          replay_requested_at: nil
        },
        now: now
      )
      mark_reminder_sent!(delivery)
    end
    MessageProviderEventProcessor.reconcile_for!(delivery)
  rescue EmailService::DispatchBlocked
    WaitlistDelivery.reconcile_failure!(delivery) if delivery
    MessageProviderEventProcessor.reconcile_for!(delivery) if delivery
    nil
  rescue StandardError => error
    if delivery&.paced_bulk? && error.is_a?(Resend::Error::RateLimitExceededError)
      provider_wait = EmailRateSlot.extract_retry_after_seconds(error)
      EmailRateSlot.backoff!(seconds: provider_wait || EmailRateSlot.fallback_rate_limit_backoff_seconds(executions: executions))
    end
    with_delivery_lock(delivery) do
      owns_attempt = if lease_claimed
        delivery.send_lease_token == lease_token &&
          (expected_attempts.nil? || delivery.attempts == expected_attempts)
      else
        delivery.send_lease_token.nil? || delivery.send_lease_token == lease_token
      end
      if !terminal?(delivery) && owns_attempt
        # A definite rejection or pre-I/O abort can clear uncertainty only if no
        # older attempt was already unknown. Never reinterpret an earlier lost response.
        unknown = delivery.unconfirmed_provider_result? || previously_unknown == true
        no_provider_io = lease_claimed && delivery.send_lease_token == lease_token && delivery.dispatch_provider_io_started == false
        unknown = false if !previously_unknown && (known_rejection?(error) || no_provider_io)
        invalid_recipient = MessageAddressFailure.synchronous?(error)
        now = Time.current
        attrs = {
          status: invalid_recipient ? :suppressed : :failed,
          failed_at: invalid_recipient ? nil : now,
          suppressed_at: invalid_recipient ? now : delivery.suppressed_at,
          provider_outcome_unknown: unknown, last_error: "#{error.class}: #{error.message}".first(1000),
          metadata: invalid_recipient ? delivery.metadata.merge("provider_address_invalid" => true) : delivery.metadata,
          reconciled_at: nil,
          send_lease_token: nil, send_lease_expires_at: nil
        }
        attrs[:replay_requested_at] = nil if invalid_recipient && !unknown
        delivery.update_with_finalization!(attrs, now: now)
      end
    end if delivery
    WaitlistDelivery.reconcile_failure!(delivery) if delivery
    Sentry.capture_exception(error, extra: { message_delivery_id: delivery_id })
    raise
  ensure
    if delivery
      delivery.rendering_under_delivery_lock = false
      delivery.dispatch_prior_attempt_state = nil
      delivery.dispatch_previously_unknown = nil
      delivery.dispatch_expected_attempts = nil
      delivery.dispatch_provider_io_started = nil
      delivery.dispatch_current_job_ids = nil
    end
  end

  private

  # Waits for the enqueue-time reservation and any 429 cooldown before any
  # domain lock or attempt claim. The gap between actual provider requests is
  # enforced later, after payload preparation (space_paced_dispatch).
  def pace_bulk_transactional_before_lock(delivery)
    if bulk_roster_mail_paused?(delivery)
      log_bulk_mail_release_paused(delivery, stage: :pace)
      return :deferred
    end
    return :proceed if RosterImports::MailReleaser.delivery_ineligibility_reason(delivery).present?

    spacing = EmailRateSlot.bulk_transactional_spacing_seconds
    solid_queue = queue_adapter.is_a?(ActiveJob::QueueAdapters::SolidQueueAdapter)
    target = delivery.paced_slot_at

    MAX_PACE_PASSES.times do
      backoff_until = EmailRateSlot.peek_backoff_until
      if backoff_until.present? && backoff_until > Time.current && (target.nil? || target < backoff_until)
        target = reserve_paced_slot!(delivery, spacing: spacing, min_time: backoff_until)
      elsif target.nil?
        # Fallback only when a bulk delivery was enqueued without a pre-reserved slot.
        target = reserve_paced_slot!(delivery, spacing: spacing)
      end
      return :deferred if wait_for_paced_start(delivery, target, solid_queue) == :deferred
      # Another paced send may have recorded a 429 cooldown during the wait.
      return :proceed unless paced_cooldown_active?
    end

    # The cooldown kept moving: defer on every adapter rather than send through it.
    resume_at = [target, EmailRateSlot.peek_backoff_until, Time.current].compact.max
    RosterImports::MailPacer.record_paced_slot!(delivery, resume_at)
    self.class.set(wait_until: resume_at).perform_later(delivery.id)
    :deferred
  end

  # Spaces actual provider requests on the paced bulk lane. Runs after payload
  # preparation and outside every row lock, so render time cannot shorten the
  # gap. A delivery deferred here keeps the start it claimed, so waking for it
  # does not claim (and waste) another gap slot; a claim older than one spacing
  # is stale, because the next claimant may already have sent. Deferring returns
  # the attempt this execution claimed, so no provider attempt is charged.
  def space_paced_dispatch(delivery, lease_token:, expected_attempts:, previously_unknown:)
    spacing = EmailRateSlot.bulk_transactional_spacing_seconds
    solid_queue = queue_adapter.is_a?(ActiveJob::QueueAdapters::SolidQueueAdapter)
    held = delivery.paced_dispatch_claim_at
    start = if held && Time.current <= held + spacing
      held
    else
      EmailRateSlot.claim_dispatch_start!(spacing: spacing)
    end

    # Other adapters wait inline, but never past the send lease this attempt holds.
    max_inline_wait = solid_queue ? MAX_INLINE_PACE_WAIT : SEND_LEASE - (PROVIDER_TIMEOUT * 2)
    if (start - Time.current) > max_inline_wait
      return defer_paced_dispatch!(delivery, start, claim: start, lease_token: lease_token,
        expected_attempts: expected_attempts, previously_unknown: previously_unknown)
    end
    EmailRateSlot.sleep_until!(start)
    backoff_until = EmailRateSlot.peek_backoff_until
    if backoff_until.present? && backoff_until > Time.current
      return defer_paced_dispatch!(delivery, backoff_until, lease_token: lease_token,
        expected_attempts: expected_attempts, previously_unknown: previously_unknown)
    end

    RosterImports::MailPacer.clear_paced_dispatch_claim!(delivery)
    :proceed
  end

  def defer_paced_dispatch!(delivery, resume_at, lease_token:, expected_attempts:, previously_unknown:, claim: nil)
    with_delivery_lock(delivery) do
      unless delivery.send_lease_token == lease_token && delivery.attempts == expected_attempts
        raise UnknownProviderResult, "Provider request lease changed; reconcile acceptance before replay"
      end

      release_unsent_attempt!(delivery, previously_unknown: previously_unknown)
    end
    RosterImports::MailPacer.record_paced_slot!(delivery, resume_at, dispatch_claim: claim)
    self.class.set(wait_until: resume_at).perform_later(delivery.id)
    :deferred
  end

  def reserve_paced_slot!(delivery, spacing:, min_time: nil)
    slot_time = EmailRateSlot.reserve_slot_time!(spacing: spacing, min_time: min_time)
    RosterImports::MailPacer.record_paced_slot!(delivery, slot_time)
    slot_time
  end

  def wait_for_paced_start(delivery, target, solid_queue)
    if (target - Time.current) > MAX_INLINE_PACE_WAIT && solid_queue
      self.class.set(wait_until: target).perform_later(delivery.id)
      return :deferred
    end
    EmailRateSlot.sleep_until!(target)
    nil
  end

  def paced_cooldown_active?
    backoff_until = EmailRateSlot.peek_backoff_until
    backoff_until.present? && backoff_until > Time.current
  end

  # Ensures guest orders (legacy orders with nil expiry, or orders whose event
  # was postponed past the current expiry window) receive an updated access
  # window BEFORE acquiring the delivery row lock so rendering inside the
  # delivery lock NEVER locks orders (docs/LOCKING.md).
  def ensure_guest_order_access_before_lock!(delivery)
    return if terminal?(delivery) || delivery.prepared_payload_present? || delivery.content_replay_blocked?
    return unless GUEST_ORDER_LINK_TEMPLATES.include?(delivery.template)
    return if delivery.template == "order_recovery"

    order = if delivery.template == "pass_event_change" && delivery.metadata["event_change_id"].present?
      change = EventChange.find_by(id: delivery.metadata["event_change_id"])
      (change && EmailService.resolve_pass_event_change_target(delivery, change)&.fetch(:order)) || delivery.order
    else
      delivery.order
    end
    return unless order && order.user_id.nil? && order.guest_access_revoked_at.nil? &&
      order.retention_anonymized_at.nil?
    return if order.roster_order? && (order.roster_no_email? || order.roster_confirmation_held?)
    if delivery.template == TicketReminders::Eligibility::TEMPLATE && order.roster_order? &&
        !TicketReminders::Eligibility.roster_confirmation_sent?(order.roster_participant_ticket, buyer_email: order.buyer_email)
      return
    end
    return unless guest_access_extension_needed?(order)

    order.with_lock do
      next unless order.user_id.nil? && order.guest_access_revoked_at.nil? &&
        order.retention_anonymized_at.nil?
      next if order.roster_order? && (order.roster_no_email? || order.roster_confirmation_held?)
      if delivery.template == TicketReminders::Eligibility::TEMPLATE && order.roster_order? &&
          !TicketReminders::Eligibility.roster_confirmation_sent?(order.roster_participant_ticket, buyer_email: order.buyer_email)
        next
      end
      next unless guest_access_extension_needed?(order)

      # Computed under the lock so an event edit committed before it was
      # acquired cannot leave a link that expires before the new event date.
      target_expires_at = GuestOrderAccess.default_expires_at(order)
      order.update!(guest_access_expires_at: [order.guest_access_expires_at, target_expires_at].compact.max)
    end
    delivery.association(:order).reload if delivery.order_id == order.id && delivery.association(:order).loaded?
  end

  def guest_access_extension_needed?(order, now: Time.current)
    current_expiry = order.guest_access_expires_at
    return true if current_expiry.nil?

    event_end = order.event&.ends_at || order.event&.starts_at
    event_floor = event_end ? event_end + GuestOrderAccess::AFTER_EVENT : nil
    return true if event_floor && current_expiry < event_floor

    target_expires_at = GuestOrderAccess.default_expires_at(order, from: now)
    current_expiry < (target_expires_at - GUEST_ACCESS_REFRESH_BUFFER)
  end

  def compute_retry_wait(executions:)
    delivery = @current_delivery || MessageDelivery.find_by(id: arguments.first)
    poly_wait = determine_delay(seconds_or_duration_or_algorithm: :polynomially_longer, executions: executions)
    return poly_wait.to_f unless delivery&.bulk_transactional?

    slot_time = EmailRateSlot.reserve_slot_time!(
      spacing: EmailRateSlot.bulk_transactional_spacing_seconds,
      min_time: Time.current + poly_wait.to_f
    )
    RosterImports::MailPacer.record_paced_slot!(delivery, slot_time)
    [(slot_time - Time.current).ceil, 1].max
  end

  def compute_rate_limit_retry_wait(error, executions:)
    delivery = @current_delivery || MessageDelivery.find_by(id: arguments.first)
    provider_wait = EmailRateSlot.extract_retry_after_seconds(error)
    base_wait = provider_wait || EmailRateSlot.fallback_rate_limit_backoff_seconds(executions: executions)
    return [base_wait.ceil, 1].max unless delivery&.bulk_transactional?

    slot_time = EmailRateSlot.reserve_slot_time!(
      spacing: EmailRateSlot.bulk_transactional_spacing_seconds,
      min_time: Time.current + base_wait
    )
    RosterImports::MailPacer.record_paced_slot!(delivery, slot_time)
    [(slot_time - Time.current).ceil, base_wait.ceil, 1].max
  end

  def bulk_roster_mail_paused?(delivery)
    delivery.bulk_transactional? && !RosterImports::Config.mail_release_enabled?
  end

  def ticket_reminder_paused?(delivery)
    TicketReminders::Eligibility.paused_for_delivery?(delivery)
  end

  def log_bulk_mail_release_paused(delivery, stage:)
    Rails.logger.warn(
      "[MessageDeliveryJob] Paused bulk_transactional delivery #{delivery.id} " \
      "(stage=#{stage} status=#{delivery.status} reason=roster_mail_release_disabled)"
    )
  end

  def log_ticket_reminder_paused(delivery, stage:)
    reason = TicketReminders::Eligibility.enabled? ? "roster_mail_release_disabled" : "ticket_reminders_disabled"
    Rails.logger.warn(
      "[MessageDeliveryJob] Paused ticket_reminder delivery #{delivery.id} " \
      "(stage=#{stage} status=#{delivery.status} reason=#{reason})"
    )
  end

  def pause_delivery_for_kill_switch!(delivery, previously_unknown:, clear_lease:)
    if delivery.template == TicketReminders::Eligibility::TEMPLATE
      log_ticket_reminder_paused(delivery, stage: :dispatch)
    else
      log_bulk_mail_release_paused(delivery, stage: :dispatch)
    end
    return unless clear_lease

    release_unsent_attempt!(delivery, previously_unknown: previously_unknown)
  end

  # Stops this execution before provider I/O, so return the attempt it claimed
  # (recovery only resumes rows under the attempt cap) and restore the prior
  # unknown marker and attempt timestamp so a resumed replay keeps its original
  # provider replay window.
  def release_unsent_attempt!(delivery, previously_unknown:)
    prior = delivery.dispatch_prior_attempt_state
    reverted_attempts = [delivery.attempts - 1, 0].max
    attempted_at = if prior
      prior[:provider_attempted_at]
    elsif reverted_attempts.zero? && !previously_unknown
      nil
    else
      delivery.provider_attempted_at
    end
    delivery.update!(
      status: :queued,
      attempts: reverted_attempts,
      provider_attempted_at: attempted_at,
      provider_outcome_unknown: previously_unknown == true,
      send_lease_token: nil,
      send_lease_expires_at: nil
    )
  end

  def block_delivery!(delivery, status:, reason:, previously_unknown:, clear_lease:)
    now = Time.current
    attrs = { status: status, last_error: reason }
    attrs[:suppressed_at] = now if status == :suppressed
    if clear_lease
      attrs.merge!(provider_outcome_unknown: previously_unknown == true, send_lease_token: nil, send_lease_expires_at: nil)
    elsif previously_unknown
      attrs[:provider_outcome_unknown] = true
    end
    attrs[:replay_requested_at] = nil unless previously_unknown == true
    delivery.update_with_finalization!(attrs, now: now)
  end

  def evaluate_dispatch_gate(delivery)
    if delivery.template != "privacy_request_confirmation" && PrivacyEmailSuppression.for?(delivery.recipient)
      return { status: :suppressed, reason: "Privacy deletion suppression" }
    end
    if withdrawn_event_update?(delivery)
      return { status: :cancelled, reason: "The update was removed or event sales are suspended" }
    end
    if delivery.template == "door_payment_link" && !Commerce::OnlineDoorSale.link_available?(delivery.order)
      return { status: :cancelled, reason: "Door payment link is no longer active" }
    end
    if obsolete_reminder?(delivery)
      return { status: :cancelled, reason: "Reminder was cancelled or rescheduled" }
    end
    if ticket_reminder_paused?(delivery)
      reason = TicketReminders::Eligibility.enabled? ?
        "Roster confirmation mail release is disabled" :
        "Pre-event ticket reminder emails are disabled"
      return {
        pause_for_kill_switch: true,
        status: :queued,
        reason: reason
      }
    end
    if (ticket_reminder_reason = obsolete_ticket_reminder_reason(delivery))
      return { status: :cancelled, reason: ticket_reminder_reason }
    end
    if obsolete_invitation?(delivery)
      return { status: :cancelled, reason: "Invitation was accepted, revoked, expired or resent" }
    end
    if obsolete_ticket_transfer?(delivery)
      return { status: :cancelled, reason: "Ticket transfer is no longer active or eligible" }
    end
    if obsolete_waitlist?(delivery)
      return { status: :cancelled, reason: "Waitlist request or offer is no longer active" }
    end
    if obsolete_waiver_link?(delivery)
      return { status: :cancelled, reason: "Waiver signing link is no longer active" }
    end
    if obsolete_platform_confirmation?(delivery)
      return { status: :cancelled, reason: "Platform confirmation link is no longer active" }
    end
    if obsolete_order_recovery?(delivery)
      return { status: :cancelled, reason: "Guest order recovery link is no longer active" }
    end
    if obsolete_guest_order_link?(delivery)
      return { status: :cancelled, reason: "Guest order confirmation link is no longer active" }
    end
    if obsolete_privacy_request_confirmation?(delivery)
      return { status: :cancelled, reason: "Privacy export link is no longer active" }
    end
    if obsolete_event_change?(delivery)
      return { status: :cancelled, reason: "This is not a material event change" }
    end
    if delivery.template == "fee_change_notice" &&
        !FeeChangeNotice.find(delivery.metadata.fetch("fee_change_notice_id")).effective_owner?
      return {
        status: :cancelled,
        reason: "Recipient is no longer an effective owner",
        after_block: ->(row) do
          AuditLogger.record!(action: "site_settings.fee_change_notice_skipped", auditable: row,
            metadata: { fee_change_notice_id: row.metadata.fetch("fee_change_notice_id"), reason: "owner_removed" })
        end
      }
    end
    if delivery.suppressed_recipient? || (delivery.promotional? &&
        (delivery.event || delivery.audience_mailing) &&
        (delivery.marketing_unsubscribed? ||
          (delivery.requires_marketing_consent? &&
            !MarketingConsent.opted_in?(organization: delivery.event.organization, email: delivery.recipient)) ||
          !current_marketing_address?(delivery)))
      return {
        status: :suppressed,
        reason: "Send blocked by applicable unsubscribe, provider suppression, or missing mailing address"
      }
    end
    if delivery.template == "waitlist_offer"
      if (reason = waitlist_offer_closed_reason(delivery))
        return { waitlist_offer_close: true, reason: reason }
      end
      unless delivery.event&.reload&.publicly_visible?
        return { waitlist_offer_close: true, reason: "Event is no longer public" }
      end
    end
    if (roster_reason = RosterImports::MailReleaser.delivery_ineligibility_reason(delivery))
      return { status: :cancelled, reason: roster_reason }
    end
    if delivery.template == "order_recovery" && delivery.order&.roster_confirmation_held?
      return { status: :cancelled, reason: "Roster order confirmation is currently held" }
    end
    if bulk_roster_mail_paused?(delivery)
      return {
        pause_for_kill_switch: true,
        status: :queued,
        reason: "Roster confirmation mail release is disabled"
      }
    end
    template_eligibility = self.class.evaluate_template_eligibility(delivery, phase: :dispatch)
    unless template_eligibility[:allowed]
      return { status: template_eligibility[:status], reason: template_eligibility[:reason] }
    end

    nil
  end

  # Authorization is checked after pacing, in a short transaction. Revocation
  # after this check cannot withdraw an in-flight provider request. Never hold
  # an organizer lock across HTTP; the durable lease/key govern retries (PR #233
  # B3/N1 door check-in lock isolation).
  def dispatch_with_campaign_authorization(delivery, previously_unknown)
    result = self.class.authorize_campaign_dispatch!(
      delivery,
      lease_token: @current_lease_token,
      previously_unknown: previously_unknown,
      expected_attempts: delivery.dispatch_expected_attempts
    )
    return :authorization_cancelled if result == :authorization_cancelled

    yield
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
      return true if offer.nil? || !offer.active? || offer.order_id.present?
      if (token = prepared_link_token(delivery, /waitlist_offer=([^"&'\s<>]+)/))
        return true unless WaitlistCredential.find_offer(token)&.id == offer.id
      end
      false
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
    now = Time.current
    attrs = { status: :cancelled, last_error: reason, reconciled_at: now }
    if clear_lease
      attrs.merge!(provider_outcome_unknown: previously_unknown == true, send_lease_token: nil, send_lease_expires_at: nil)
    elsif previously_unknown
      attrs[:provider_outcome_unknown] = true
    end
    attrs[:replay_requested_at] = nil unless previously_unknown == true
    delivery.update_with_finalization!(attrs, now: now)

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
    self.class.terminal?(delivery)
  end

  def obsolete_reminder?(delivery)
    return false unless delivery.template == "event_reminder"

    reminder = EventReminder.find_by(id: delivery.metadata["event_reminder_id"])
    scheduled_for = delivery.metadata["scheduled_for"]
    reminder.nil? || !reminder.pending? || scheduled_for.blank? || reminder.remind_at.iso8601(6) != scheduled_for
  end

  def obsolete_ticket_reminder_reason(delivery)
    TicketReminders::Eligibility.delivery_ineligibility_reason(delivery)
  end

  # An invitation email whose link is no longer active or current must never go
  # out, including on retry after preparation: a newer link (or revocation)
  # supersedes it while preserving any prior unknown outcome for reconciliation.
  def obsolete_invitation?(delivery)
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
    return true if !open || invitation.invitation_version != delivery.metadata["invitation_version"].to_i

    if delivery.template == "organization_invitation"
      if (token = prepared_link_token(delivery, %r{/organization-invitations/accept\?token=([^"&'\s<>]+)}))
        payload = SignedCredential.verify(namespace: "organization_invitation", token: token)
        return true unless payload &&
          (payload["membership_id"] || payload[:membership_id]).to_i == invitation.id &&
          (payload["version"] || payload[:version]).to_i == invitation.invitation_version
      end
    elsif (token = prepared_link_token(delivery, %r{/platform-invitations/accept\?token=([^"&'\s<>]+)}))
      payload = SignedCredential.verify(namespace: PlatformInvitations::NAMESPACE, token: token)
      return true unless payload &&
        payload["invitation_id"].to_i == invitation.id &&
        payload["version"].to_i == invitation.invitation_version
    end
    false
  end

  def obsolete_ticket_transfer?(delivery)
    return false unless delivery.template == "ticket_transfer"

    transfer = TicketTransfer.includes(ticket: [:event, :order, :ticket_type]).find_by(id: delivery.metadata["ticket_transfer_id"])
    return true if transfer.nil? || !transfer.active?
    return true if delivery.ticket_id.present? && transfer.ticket_id != delivery.ticket_id
    return true unless transfer.recipient_email.casecmp?(delivery.recipient.to_s.strip)
    if delivery.metadata.key?("token_version") && transfer.token_version != delivery.metadata["token_version"].to_i
      return true
    end
    if (token = prepared_link_token(delivery, %r{/ticket-transfers/accept\?token=([^"&'\s<>]+)}))
      return true unless TicketTransferCredential.find(token)&.id == transfer.id
    end

    ticket = transfer.ticket
    return true if ticket.nil? || ticket.pass_child?
    if ticket.pass_parent?
      return Passes::Transfer.block_reason(ticket, children: ticket.child_tickets.includes(:event).to_a).present?
    end

    !(ticket.issued? && ticket.event&.transfers_available? &&
      ticket.event.starts_at.present? && ticket.event.starts_at > Time.current &&
      ticket.admission_allowed?)
  end

  def obsolete_platform_confirmation?(delivery)
    return false unless delivery.template == "platform_confirmation"

    subscriber = delivery.platform_subscriber
    token = delivery.metadata["token"]
    return true if subscriber.nil? || subscriber.status != "pending" || token.blank?

    identity = Rails.application.message_verifier(:email_confirmation).verified(token, purpose: :confirm)
    return true unless identity.is_a?(Array) && identity[0] == subscriber.id &&
      ActiveSupport::SecurityUtils.secure_compare(subscriber.confirmation_nonce.to_s, identity[1].to_s)

    if (embedded = prepared_link_token(delivery, %r{/email-confirm/([^"&'\s<>]+)}))
      embedded_identity = Rails.application.message_verifier(:email_confirmation).verified(embedded, purpose: :confirm)
      return true unless embedded_identity.is_a?(Array) && embedded_identity[0] == subscriber.id &&
        ActiveSupport::SecurityUtils.secure_compare(subscriber.confirmation_nonce.to_s, embedded_identity[1].to_s)
    end
    false
  end

  def obsolete_order_recovery?(delivery)
    return false unless delivery.template == "order_recovery"
    return true if delivery.order&.guest_access_revoked_at.present?
    return true if order_recovery_recipient_changed?(delivery)

    tokens = prepared_link_tokens(delivery, /#guest_token=([^"&'\s<>]+)/)
    return false if tokens.empty?

    tokens.any? { |token| GuestOrderAccess.find(token).nil? }
  end

  # A roster recovery link must reach the order's current buyer address.
  # Recipient correction can change buyer_email without rotating guest access
  # (nothing was sent yet), so a pending recovery to the old inbox must not
  # render or send a valid link. An unprepared multi-order list renders only
  # orders still addressed to its recipient; prepared bytes cannot drop one
  # link, so any corrected order linked in them blocks the whole email. An
  # unconfirmed attempt keeps its byte-identical replay: correction counts it as
  # exposed and rotates, which the token check below then catches.
  def order_recovery_recipient_changed?(delivery)
    return false if delivery.unconfirmed_provider_result?

    recipient = delivery.recipient.to_s.strip.downcase
    list = Array(delivery.metadata["order_ids"]).size > 1 || delivery.metadata["truncated"] == true
    order_ids = list ? [] : [delivery.order_id].compact
    order_ids |= prepared_link_order_ids(delivery) if delivery.prepared_payload_present?
    return false if order_ids.empty?

    Order.where(id: order_ids, source: Order::ROSTER_SOURCES)
      .where("LOWER(BTRIM(COALESCE(buyer_email, ''))) <> ?", recipient).exists?
  end

  def prepared_link_order_ids(delivery)
    html = delivery.effective_outbound_payload["html"].to_s
    html.scan(GUEST_ORDER_URL_PATTERN).map { |order_id, _token| order_id.to_i }.uniq
  rescue MessageWirePayload::Unavailable
    []
  end

  # Frozen emails carrying a signed guest order confirmation URL must stop
  # replaying once the order is claimed or its guest credential changes.
  # Valid guest links and account-only confirmations (no #guest_token=) proceed.
  def obsolete_guest_order_link?(delivery)
    return false unless GUEST_ORDER_LINK_TEMPLATES.include?(delivery.template)
    return false unless delivery.prepared_payload_present?

    html = delivery.effective_outbound_payload["html"].to_s
    return false if html.blank?

    matches = html.scan(GUEST_ORDER_URL_PATTERN).uniq
    return false if matches.empty?

    matches.any? do |order_id_str, raw_token|
      found = GuestOrderAccess.find(CGI.unescape(raw_token))
      found.nil? ||
        found.id != order_id_str.to_i ||
        (delivery.template != "order_recovery" && delivery.order_id.present? && found.id != delivery.order_id)
    end
  rescue MessageWirePayload::Unavailable
    false
  end

  def obsolete_privacy_request_confirmation?(delivery)
    return false unless delivery.template == "privacy_request_confirmation"

    privacy_request = delivery.privacy_request
    return false unless privacy_request&.kind == "access"
    return true unless privacy_request.status == "completed"

    if (token = prepared_link_token(delivery, %r{/api/v1/privacy_export\?token=([^"&'\s<>]+)}))
      return true unless PrivacyRequestAccess.find(token)&.id == privacy_request.id
    end
    false
  end

  def prepared_link_token(delivery, pattern)
    prepared_link_tokens(delivery, pattern).first
  end

  def prepared_link_tokens(delivery, pattern)
    return [] unless delivery.prepared_payload_present?

    html = delivery.effective_outbound_payload["html"].to_s
    return [] if html.blank?

    html.scan(pattern).flatten.uniq.map { |raw| CGI.unescape(raw) }
  rescue MessageWirePayload::Unavailable
    []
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
    return false unless delivery.attempts.zero? && !delivery.prepared_request? && delivery.provider_attempted_at.nil?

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
      !delivery.prepared_request? && delivery.provider_attempted_at.nil?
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
    return true if delivery.ticket_id.present? && link.ticket_id != delivery.ticket_id
    return true unless link.recipient_email.casecmp?(delivery.recipient.to_s.strip)
    if (token = prepared_link_token(delivery, %r{/waivers/sign#token=([^"&'\s<>]+)}))
      return true unless WaiverSigningLink.find_by_raw_token(token)&.id == link.id
    end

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

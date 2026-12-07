# frozen_string_literal: true

class DataRetention
  Protected = Class.new(StandardError)
  DestructiveDisabled = Class.new(StandardError)
  InFlightDelivery = Class.new(StandardError)
  CONFIG = Rails.root.join("config/data_retention.yml")
  BATCH_SIZE = 100
  # Only abandoned checkout artifacts may be removed with an order. New foreign
  # key children are blockers until explicitly reviewed here.
  UNISSUED_TERMINAL_STATUSES = %w[cancelled expired].freeze
  # Long enough for Stripe's webhook retries to complete a late payment.
  UNISSUED_ATTENDEE_GRACE = "7_days"
  PENDING_ORDER_CHILDREN = %w[seat_holds catalog_item_holds inventory_holds seat_hold_sessions
    order_items promo_redemptions referral_attributions acquisition_attributions marketplace_funnel_events].freeze
  # Provider references on a legacy order may predate local Payment rows. Audit
  # this list against orders in schema.rb when adding a new checkout provider.
  ORDER_PROVIDER_REFERENCES = %w[stripe_payment_intent_id stripe_refund_id].freeze

  def self.schedule
    @schedule ||= YAML.safe_load_file(CONFIG).fetch("tables")
  end

  def self.cutoff(period, at: Time.current)
    case period
    when "7_years_after_year_end" then Time.zone.local(at.year - 7, 1, 1)
    when "13_months" then at - 13.months
    when "3_years_after_withdrawal" then at - 3.years
    when "2_days" then at - 2.days
    when "7_days" then at - 7.days
    when "30_days" then at - 30.days
    when "90_days" then at - 90.days
    else nil
    end
  end

  def self.dry_run?
    return true if ActiveModel::Type::Boolean.new.cast(ENV["DATA_RETENTION_DRY_RUN"])
    !destructive_enabled?
  end

  def self.destructive_enabled?
    ENV["DATA_RETENTION_DESTRUCTIVE_ENABLED"] == "true" &&
      SiteSetting.first&.retention_purge_enabled? == true
  end

  def self.ensure_destructive_enabled!
    raise DestructiveDisabled, "Destructive retention is disabled" if dry_run?
  end

  def self.reconciliation_audits_for_orders(order_ids)
    ids = Array(order_ids)
    AuditLog.where(auditable_type: "Refund", auditable_id: Refund.where(order_id: ids).select(:id))
      .or(AuditLog.where(auditable_type: "Dispute", auditable_id: Dispute.where(order_id: ids).select(:id)))
      .or(AuditLog.where(auditable_type: "EventCancellationRefundItem",
        auditable_id: EventCancellationRefundItem.where(order_id: ids).select(:id)))
      .or(AuditLog.where(auditable_type: "EventChangeResponse",
        auditable_id: EventChangeResponse.where(order_id: ids).select(:id)))
  end

  def self.reconciliation_digests_for_orders(orders)
    references = Array(orders).map(&:reference)
    scope = MessageDelivery.where(template: "refund_reconciliation_digest")
    return scope.none if references.empty?

    references.map do |reference|
      scope.where("metadata @> ?", { items: [{ order_reference: reference }] }.to_json)
    end.reduce(&:or)
  end

  def self.anonymize_order!(order, eligible_ticket_ids: nil, eligible_support_note_ids: nil,
    anonymize_responses: nil, response_ticket_ids: nil, buyer_owned: true, privacy_user_id: nil, privacy_emails: nil,
    privacy_names: nil)
    ensure_destructive_enabled!
    LegalHold.with_retention_lock do
      Order.transaction(requires_new: true) do
        order.event.organization.with_lock do
          order.event.with_lock do
            order.lock!
            ensure_destructive_enabled!
            if RetentionGuard.protected?(order)
              Rails.logger.info("[DataRetention] skipped protected orders record")
              return false
            end
            anonymize_order_locked!(order, eligible_ticket_ids: eligible_ticket_ids,
              eligible_support_note_ids: eligible_support_note_ids,
              anonymize_responses: anonymize_responses, response_ticket_ids: response_ticket_ids, buyer_owned: buyer_owned,
              privacy_user_id: privacy_user_id, privacy_emails: privacy_emails, privacy_names: privacy_names)
          end
        end
      end
    end
  rescue Protected
    Rails.logger.info("[DataRetention] skipped protected orders record")
    false
  end

  def self.anonymize_order_locked!(order, eligible_ticket_ids:, eligible_support_note_ids:,
    anonymize_responses:, buyer_owned:, privacy_user_id:, privacy_emails:, privacy_names:, response_ticket_ids: nil)
    ensure_destructive_enabled!
    unless buyer_owned
      ticket_ids = Array(eligible_ticket_ids)
      anonymize_requester_tickets!(order, ticket_ids, emails: privacy_emails,
        user_id: privacy_user_id, buyer_owned: false)
      anonymize_ticket_responses!(order, response_ticket_ids || ticket_ids, emails: privacy_emails)
      scrub_attendee_details!(order, force: false)
      raise Protected if RetentionGuard.protected?(order)

      order.update_columns(user_id: nil, updated_at: Time.current)
      return true
    end
    # Keep amounts, references and status so finance and tax reporting still reconcile.
    # Use a stable synthetic address to make retries idempotent.
    replacement = "deleted+order-#{order.id}@privacy.invalid"
    ticket_ids = eligible_ticket_ids || order.tickets.where(holder_user_id: [nil, order.user_id])
      .where("holder_email IS NULL OR lower(holder_email) = ?", order.buyer_email.to_s.downcase).pluck(:id)
    snapshot_names = Array(privacy_names).filter_map { |name| name.to_s.downcase if name.present? }
    snapshot_names << order.buyer_name.to_s.downcase if buyer_owned && order.buyer_name.present?
    Ticket.where(id: ticket_ids).find_each do |ticket|
      snapshot_names << ticket.attendee_name.downcase if privacy_emails&.include?(ticket.attendee_email.to_s.downcase) &&
        ticket.attendee_name.present?
    end
    snapshot_names.uniq!
    anonymize_responses = order.tickets.count == ticket_ids.length if anonymize_responses.nil?
    if privacy_emails
      anonymize_requester_tickets!(order, ticket_ids, emails: privacy_emails,
        user_id: privacy_user_id, buyer_owned: true)
    else
      update_unheld(Ticket.where(id: ticket_ids), attendee_email: nil, attendee_name: nil, holder_email: nil,
        holder_user_id: nil, cancellation_reason: nil, qr_code: nil,
        retention_anonymized_at: Time.current, updated_at: Time.current)
    end
    # Order-wide answers belong to the whole order; per-ticket answers follow
    # the ticket (and attendee) they describe. Scheduled retention clears
    # every answer; a privacy request leaves other attendees' answers alone.
    if anonymize_responses
      responses = RegistrationResponse.where(order_id: order.id)
      responses = responses.where(ticket_id: nil) if privacy_emails
      update_unheld(responses, answer: {}, retention_anonymized_at: Time.current, updated_at: Time.current)
    end
    if privacy_emails || !anonymize_responses
      anonymize_ticket_responses!(order, response_ticket_ids || ticket_ids, emails: privacy_emails)
    end
    waiver_scope = WaiverAcceptance.where(order_id: order.id, ticket_id: [nil, *ticket_ids])
    if privacy_emails
      # Legal-claims exemption: buyer erasure requests do NOT wipe signed waiver
      # records (signatures, guardian details, IP, user agent, or minor fields).
      # They remain intact until the scheduled 7-year retention purge.
      exempt_ids = waiver_scope.where(retention_anonymized_at: nil).order(:id).pluck(:id)
      if exempt_ids.any?
        AuditLogger.record!(
          action: "waiver.erasure_exemption_applied",
          auditable: order,
          organization: order.event.organization,
          event: order.event,
          source: "system",
          metadata: {
            reason: "legal_claims_retention",
            retention_period: "7_years_after_year_end",
            waiver_acceptance_count: exempt_ids.size,
            waiver_acceptance_ids: exempt_ids
          }
        )
      end
    else
      update_unheld(waiver_scope, participant_name: nil, signed_name: nil, minor_age: nil, minor_date_of_birth: nil,
        guardian_name: nil, guardian_signed_name: nil, guardian_relationship: nil, ip_address: nil, user_agent: nil,
        signing_link_recipient_email: nil, retention_anonymized_at: Time.current, updated_at: Time.current)
    end
    waiver_links = WaiverSigningLink.where(order_id: order.id, ticket_id: ticket_ids)
    waiver_links = waiver_links.where("lower(recipient_email) IN (?)", privacy_emails) if privacy_emails
    update_unheld(waiver_links, recipient_email: replacement, participant_name: nil,
      retention_anonymized_at: Time.current, updated_at: Time.current)
    scrub_attendee_details!(order, force: true)
    transfers = TicketTransfer.where(ticket_id: ticket_ids)
    transfers = transfers.where("lower(recipient_email) IN (?)", privacy_emails) if privacy_emails
    update_unheld(transfers, recipient_email: replacement,
      recipient_name: nil, retention_anonymized_at: Time.current, updated_at: Time.current)
    deliveries = MessageDelivery.where(order_id: order.id, ticket_id: [nil, *ticket_ids])
      .or(MessageDelivery.where(ticket_id: ticket_ids))
    deliveries = deliveries.where("lower(recipient) IN (?)", privacy_emails) if privacy_emails
    anonymize_message_deliveries!(deliveries, recipient: replacement, raise_on_in_flight: privacy_emails.present?) do |delivery|
      anonymize_delivery_receipts_locked!(delivery, stamp_retention: true)
    end
    # Organizer-supplied roster mail references may name the participant.
    update_unheld(RosterParticipantTicket.where(order_id: order.id),
      confirmation_release_reference: nil, last_correction_reference: nil, updated_at: Time.current)
    update_unheld(Payment.where(order_id: order.id), provider_payload: {}, failure_message: nil, stripe_checkout_url: nil, updated_at: Time.current)
    refunds = Refund.where(order_id: order.id)
    refunds = refunds.where(requested_by_id: [nil, privacy_user_id]) if privacy_user_id
    update_unheld(refunds, provider_payload: {}, reason: nil, failure_code: nil,
      failure_message: nil, retention_anonymized_at: Time.current, updated_at: Time.current)
    update_unheld(Dispute.where(order_id: order.id), provider_payload: {}, updated_at: Time.current)
    update_unheld(PaymentEvent.where(payment_id: order.payments.select(:id)), data: {}, updated_at: Time.current)
    update_unheld(WebhookEvent.where(id: PaymentEvent.where(payment_id: order.payments.select(:id)).select(:webhook_event_id)),
      payload: {}, last_error: nil, updated_at: Time.current)
    update_unheld(FeeComponent.where(order_id: order.id), metadata: {}, updated_at: Time.current)
    update_unheld(CardPresentPaymentAttempt.where(order_id: order.id), provider_response: {}, failure_message: nil,
      updated_at: Time.current)
    update_unheld(ReconciliationException.where(order_id: order.id), details: {}, updated_at: Time.current)
    update_unheld(EventCancellationRefundItem.where(order_id: order.id), last_error: nil, updated_at: Time.current)
    notes = if eligible_support_note_ids
      SupportNote.where(id: eligible_support_note_ids)
    else
      SupportNote.where(order_id: order.id, ticket_id: [nil, *ticket_ids])
        .or(SupportNote.where(ticket_id: ticket_ids))
    end
    if privacy_emails
      patterns = privacy_emails.map { |email| "%#{ActiveRecord::Base.sanitize_sql_like(email)}%" }
      matched = notes.where(patterns.map { "body ILIKE ?" }.join(" OR "), *patterns)
      matched = matched.or(notes.where(author_user_id: privacy_user_id)) if privacy_user_id
      notes = matched
    end
    update_unheld(notes, body: "[redacted]", retention_anonymized_at: Time.current, updated_at: Time.current)
    guests = GuestListEntry.where(order_id: order.id)
    guests = guests.where("lower(guest_email) IN (?)", privacy_emails) if privacy_emails
    update_unheld(guests, guest_email: nil, guest_name: "[redacted]",
      guest_phone: nil, notes: nil, retention_anonymized_at: Time.current, updated_at: Time.current)
    AdmissionAction.where(ticket_id: ticket_ids).find_each do |action|
      if privacy_emails
        snapshot = action.attendee_snapshot
        emails = %w[attendee_email email holder_email].filter_map { |key| snapshot[key]&.to_s&.downcase }
        user_ids = %w[attendee_user_id user_id holder_user_id].filter_map { |key| snapshot[key]&.to_s }
        names = %w[attendee_name name].filter_map { |key| snapshot[key]&.to_s&.downcase }
        belongs_to_requester = if emails.any?
          emails.intersect?(privacy_emails)
        elsif user_ids.any?
          user_ids.include?(privacy_user_id.to_s)
        else
          names.intersect?(snapshot_names)
        end
        next unless belongs_to_requester
      end

      update_unheld(AdmissionAction.where(id: action.id), attendee_snapshot: {}, metadata: {},
        retention_anonymized_at: Time.current, updated_at: Time.current)
    end
    update_unheld(AcquisitionAttribution.where(order_id: order.id), visitor_hash: "[redacted]", campaign: nil,
      source: nil, medium: nil, updated_at: Time.current)
    update_unheld(MarketplaceFunnelEvent.where(order_id: order.id), visitor_hash: "[redacted]", campaign: nil,
      source: nil, medium: nil, updated_at: Time.current)
    unless privacy_emails
      update_unheld(AuditLog.where(auditable_type: "Order", auditable_id: order.id)
        .or(reconciliation_audits_for_orders([order.id])), ip_address: nil,
        before_data: {}, after_data: {}, metadata: {}, retention_anonymized_at: Time.current,
        updated_at: Time.current)
    end
    reconciliation_digests_for_orders([order]).order(:id).find_each do |delivery|
      next if privacy_emails

      LegalHold.with_retention_lock do
        delivery.with_lock do
          anonymized = anonymize_message_delivery!(delivery, preserve_recipient: true, cancel_pending: false)
          next unless anonymized

          anonymize_delivery_receipts_locked!(delivery, stamp_retention: true)
        end
      end
    end
    raise Protected if RetentionGuard.protected?(order)

    order.update_columns(buyer_email: replacement, buyer_name: "Deleted buyer", buyer_phone: nil,
      refund_reason: nil, checkout_ip_digest: nil,
      marketing_opt_in: false, platform_opt_in_at: nil, user_id: nil, guest_access_revoked_at: Time.current,
      retention_anonymized_at: Time.current, updated_at: Time.current)
    true
  end

  def self.anonymize_requester_tickets!(order, ticket_ids, emails:, user_id:, buyer_owned:)
    ensure_destructive_enabled!
    Ticket.where(id: ticket_ids).find_each do |ticket|
      ticket.with_lock do
        ensure_destructive_enabled!
        if RetentionGuard.protected?(ticket)
          Rails.logger.info("[DataRetention] skipped protected tickets record")
          next
        end
        holder_owned = ticket.holder_email.present? ? emails.include?(ticket.holder_email.downcase) :
          (user_id && ticket.holder_user_id == user_id)
        attendee_owned = emails.include?(ticket.attendee_email.to_s.downcase)
        legacy_owned = buyer_owned && ticket.holder_email.blank? && ticket.holder_user_id.nil? &&
          ticket.attendee_email.blank? && ticket.attendee_name.to_s.casecmp?(order.buyer_name.to_s)
        attrs = { updated_at: Time.current }
        attrs.merge!(holder_email: nil, holder_user_id: nil, cancellation_reason: nil, qr_code: nil) if holder_owned || legacy_owned
        attrs.merge!(attendee_email: nil, attendee_name: nil) if attendee_owned || legacy_owned
        next if attrs.size == 1

        attrs[:retention_anonymized_at] = Time.current if
          (attrs.key?(:holder_email) || ticket.holder_email.blank?) &&
          (attrs.key?(:attendee_email) || ticket.attendee_email.blank?) &&
          (attrs.key?(:attendee_name) || ticket.attendee_name.blank?)
        Ticket.where(id: ticket.id).update_all(attrs)
      end
    end
  end

  # A ticket's own answers belong to its attendee: with privacy emails, a
  # ticket naming someone else's email keeps its answers.
  def self.anonymize_ticket_responses!(order, ticket_ids, emails: nil)
    ids = Array(ticket_ids)
    ids = Ticket.where(id: ids).select { |ticket| attendee_answers_owned?(ticket, emails) }.map(&:id) if emails
    return if ids.empty?

    update_unheld(RegistrationResponse.where(order_id: order.id, ticket_id: ids), answer: {},
      retention_anonymized_at: Time.current, updated_at: Time.current)
  end

  def self.attendee_answers_owned?(ticket, emails)
    ticket.attendee_email.blank? || Array(emails).include?(ticket.attendee_email.downcase)
  end

  # Checkout keeps per-ticket attendee details on order items until tickets
  # are issued; afterwards the tickets hold the durable copy. A buyer erasure
  # (force) always clears them, so a late payment issues tickets in the
  # anonymized buyer's name instead of restoring the erased attendees. Other
  # callers clear them once tickets exist or the order ended unissued.
  def self.scrub_attendee_details!(order, force:)
    return unless force || order.tickets.exists? || UNISSUED_TERMINAL_STATUSES.include?(order.status)

    update_unheld(OrderItem.where(order_id: order.id).where("metadata ? 'attendees' OR metadata ? 'waiver_plans'"), metadata: {},
      updated_at: Time.current)
  end

  # A cancelled or expired order never issued tickets, so its attendee
  # details are not needed once a late payment can no longer complete it.
  def self.scrub_unissued_attendee_details!(order)
    ensure_destructive_enabled!
    LegalHold.with_retention_lock do
      Order.transaction(requires_new: true) do
        order.event.with_lock("FOR NO KEY UPDATE") do
          order.lock!
          ensure_destructive_enabled!
          return false unless UNISSUED_TERMINAL_STATUSES.include?(order.status) && !order.tickets.exists?
          return false if RetentionGuard.protected?(order)

          items = OrderItem.where(order_id: order.id).where("metadata ? 'attendees'")
          return false unless items.exists?

          update_unheld(items, metadata: {}, updated_at: Time.current)
          true
        end
      end
    end
  end

  def self.update_unheld(scope, **attributes)
    ensure_destructive_enabled!
    scope.find_each(batch_size: BATCH_SIZE) do |record|
      record.with_lock do
        ensure_destructive_enabled!
        if RetentionGuard.protected?(record)
          Rails.logger.info("[DataRetention] skipped protected #{record.class.table_name} record")
          next
        end
        row = record.class.where(id: record.id)
        if record.is_a?(AuditLog)
          AuditLog.redact!(row, attributes)
        elsif record.is_a?(MessageDelivery)
          raise ArgumentError, "Use DataRetention.anonymize_message_delivery! for MessageDelivery redaction"
        else
          row.update_all(attributes)
        end
      end
    end
  end

  def self.anonymize_message_deliveries!(scope, **options)
    ensure_destructive_enabled!
    scope.order(:id).find_each(batch_size: BATCH_SIZE) do |delivery|
      LegalHold.with_retention_lock do
        delivery.with_lock do
          written = anonymize_message_delivery!(delivery, **options)
          yield delivery if written && block_given?
        end
      end
    end
  end

  def self.receipts_for_delivery(delivery)
    scope = MessageProviderEvent.where(message_delivery_id: delivery.id)
    if delivery.provider.present? && delivery.provider_id.present?
      scope = scope.or(
        MessageProviderEvent.where(provider: delivery.provider, provider_message_id: delivery.provider_id)
      )
    end
    scope
  end

  def self.anonymize_delivery_receipts_locked!(delivery, stamp_retention: false)
    receipts_for_delivery(delivery).order(:id).find_each do |event|
      anonymize_message_provider_event!(event, stamp_retention: stamp_retention, delivery: delivery)
    end
  end

  def self.anonymize_message_delivery!(delivery, recipient: "deleted@privacy.invalid",
    preserve_recipient: false, cancel_pending: true, clear_digests: false,
    stamp_retention: true, raise_on_in_flight: false)
    ensure_destructive_enabled!
    written = false
    LegalHold.with_retention_lock do
      delivery.with_lock do
        ensure_destructive_enabled!
        if RetentionGuard.protected?(delivery)
          Rails.logger.info("[DataRetention] skipped protected message_deliveries record")
          next
        end
        if delivery.active_send_lease?
          raise InFlightDelivery, "An email delivery is currently in flight; retry after it settles" if raise_on_in_flight

          Rails.logger.info("[DataRetention] skipped in-flight message_deliveries record")
          next
        end

        now = Time.current
        preserved_metadata = delivery.metadata.is_a?(Hash) ?
          delivery.metadata.slice("provider_address_invalid", "bounce_classification") : {}
        if delivery.bounced? && preserved_metadata["bounce_classification"].blank?
          preserved_metadata["bounce_classification"] = WaitlistDelivery.transient_bounce?(delivery) ? "transient" : "definitive"
        end
        attrs = {
          metadata: preserved_metadata,
          outbound_payload: {},
          encrypted_outbound_payload: nil,
          outbound_wire_body: nil,
          encrypted_outbound_wire_body: nil,
          wire_body_digest: nil,
          last_error: nil,
          release_reference: nil,
          correction_reference: nil,
          send_lease_token: nil,
          send_lease_expires_at: nil
        }
        attrs[:recipient] = recipient unless preserve_recipient
        if (cancel_pending || delivery.prepared_request?) &&
            %w[queued delayed failed].include?(delivery.status) &&
            delivery.provider_id.blank?
          attrs[:status] = :cancelled
        end
        if clear_digests
          attrs[:payload_digest] = nil
          attrs[:transport_context_digest] = nil
        end
        attrs[:retention_anonymized_at] = now if stamp_retention
        if delivery.prepared_request? || (!preserve_recipient && delivery.recipient != recipient) ||
            delivery.content_replay_blocked?
          attrs[:content_replay_blocked_at] = delivery.content_replay_blocked_at || now
          attrs[:content_replay_block_reason] = delivery.content_replay_block_reason || "privacy_redacted"
        end

        delivery.with_content_redaction_bypass(reason: "privacy_redacted") do
          delivery.update_with_finalization!(attrs, now: now)
        end
        written = true
      end
    end
    written
  end

  def self.unfinished_privacy_request?(record, at: Time.current)
    return false unless record.is_a?(PrivacyRequest)
    if record.executed_at.nil?
      return !record.abandoned_guest_challenge?(at: at)
    end
    return true if record.unresolved_external_cleanup? || record.external_cleanup_lease_active?

    result = record.result
    return false unless result.is_a?(Hash)

    %w[confirmation_handoff_pending confirmation_cleanup_pending execution_audit_pending]
      .any? { |marker| result[marker] == true }
  end

  def self.active_or_pending_delivery?(record, at: Time.current)
    return false unless record.is_a?(MessageDelivery)
    return true if record.delayed?
    return record.queued? unless record.template == PrivacyRequest::GUEST_CHALLENGE_TEMPLATE

    eligibility_time = [at, Time.current].min
    return true if record.active_send_lease?(eligibility_time) || record.privacy_request&.live_guest_challenge?(at: at)
    return false unless record.queued?
    return true if record.provider_id.present?
    return false if record.send_lease_expires_at.present? || record.attempts.positive?

    record.created_at > eligibility_time - PrivacyRequest::GUEST_CHALLENGE_LIFETIME
  end

  # The content age cutoff never moves past wall time: a future +at+ cannot
  # widen the window to content finalized less than 30 days ago.
  def self.delivery_content_purge_cutoff(at: Time.current)
    cutoff(MessageDelivery::CONTENT_PURGE_RETENTION_PERIOD, at: [at, Time.current].min)
  end

  def self.delivery_content_purge_eligible?(delivery, at: Time.current,
    cutoff: delivery_content_purge_cutoff(at: at))
    return false unless delivery.is_a?(MessageDelivery)
    return false unless delivery.content_finalized_at.present? && cutoff.present? && delivery.content_finalized_at <= cutoff
    return false if delivery.content_purged_at.present?

    eligibility_time = [at, Time.current].min
    return false if delivery.active_send_lease?(eligibility_time)
    return false if delivery.pending_replay?(eligibility_time)
    return false if delivery.unconfirmed_provider_result?
    return false if delivery.retryable?(eligibility_time)
    return false if delivery.campaign_reauthorization_pending?
    return false if active_or_pending_delivery?(delivery, at: at)
    return false if delivery.privacy_request && unfinished_privacy_request?(delivery.privacy_request, at: at)
    return false if RetentionGuard.protected?(delivery)

    true
  end

  # Lock order (docs/LOCKING.md): LegalHold.with_retention_lock -> MessageDelivery row lock.
  # Clears both legacy and encrypted payload/wire columns and the wire digest atomically
  # with the terminal content_purged no-replay disposition while preserving outcome,
  # receipt, provider IDs, and audit metadata intact.
  def self.purge_delivery_content!(delivery, at: Time.current, skip_locked: false)
    ensure_destructive_enabled!
    cutoff_time = delivery_content_purge_cutoff(at: at)
    written = false

    LegalHold.with_retention_lock do
      locked = if skip_locked
        MessageDelivery.where(id: delivery.id).lock("FOR UPDATE SKIP LOCKED").first
      else
        delivery.lock!
        delivery
      end
      next unless locked

      ensure_destructive_enabled!
      unless delivery_content_purge_eligible?(locked, at: at, cutoff: cutoff_time)
        Rails.logger.info("[DataRetention] skipped ineligible message_deliveries content purge record")
        next
      end

      purge_time = [Time.current, locked.content_finalized_at].max
      cleaned_metadata = locked.metadata.is_a?(Hash) ?
        locked.metadata.except(*MessageDelivery::PURGED_METADATA_CONTENT_KEYS) : {}
      attrs = {
        outbound_payload: {},
        encrypted_outbound_payload: nil,
        outbound_wire_body: nil,
        encrypted_outbound_wire_body: nil,
        wire_body_digest: nil,
        content_purged_at: purge_time,
        content_replay_blocked_at: locked.content_replay_blocked_at || purge_time,
        content_replay_block_reason: locked.content_replay_block_reason || "content_purged"
      }
      attrs[:metadata] = cleaned_metadata if locked.metadata.is_a?(Hash) && cleaned_metadata != locked.metadata
      locked.with_content_redaction_bypass(reason: "content_purged") do
        locked.update!(attrs)
      end
      written = true
    end

    written
  rescue ActiveRecord::RecordNotFound
    false
  end

  # Keep only minimal non-diagnostic semantic tokens while a receipt has not
  # been applied yet so normal reconciliation produces the same classification
  # as uninterrupted processing: bounce severity and invalid-address evidence.
  # Once processed, the delivery carries that evidence and the payload can clear.
  def self.redacted_receipt_payload(event_type:, payload:, processed:)
    return {} if processed
    return {} unless payload.is_a?(Hash)

    if event_type == "email.bounced"
      return { "bounce" => { "type" => "Transient" } } if payload.dig("bounce", "type") == "Transient"
      return { "bounce" => { "type" => "Permanent", "subType" => "NoEmail" } } if MessageAddressFailure.payload?(payload)
    elsif event_type == "email.failed"
      return { "error" => { "code" => "invalid_recipient" } } if MessageAddressFailure.payload?(payload)
    end

    {}
  end

  def self.anonymize_message_provider_event!(event, stamp_retention: false, delivery: nil)
    ensure_destructive_enabled!
    event.with_lock do
      ensure_destructive_enabled!
      if RetentionGuard.protected?(event)
        Rails.logger.info("[DataRetention] skipped protected message_provider_events record")
        next false
      end

      anonymize_message_provider_event_locked!(event, stamp_retention: stamp_retention, delivery: delivery)
      true
    end
  end

  def self.anonymize_message_provider_event_locked!(event, stamp_retention: false, delivery: nil)
    preserve_bounce_classification_for_receipt!(event, delivery: delivery)
    target_payload = redacted_receipt_payload(
      event_type: event.event_type,
      payload: event.payload,
      processed: event.processed_at.present?
    )
    attrs = {}
    attrs[:payload] = target_payload if event.payload != target_payload
    attrs[:processing_error] = nil if event.processing_error.present?
    attrs[:retention_anonymized_at] = Time.current if stamp_retention && event.retention_anonymized_at.nil?
    return if attrs.empty?

    attrs[:updated_at] = Time.current
    MessageProviderEvent.where(id: event.id).update_all(attrs)
  end

  def self.preserve_bounce_classification_for_receipt!(event, delivery: nil)
    return unless event.is_a?(MessageProviderEvent) && event.event_type == "email.bounced"

    delivery ||= event.message_delivery
    return unless delivery&.bounced?
    metadata = delivery.metadata.is_a?(Hash) ? delivery.metadata : {}
    classification = WaitlistDelivery.transient_bounce?(delivery, settled_only: true) ? "transient" : "definitive"
    return if metadata["bounce_classification"] == classification

    delivery.update_columns(
      metadata: metadata.merge("bounce_classification" => classification),
      updated_at: Time.current
    )
  end

  def self.unresolved_money?(order)
    RetentionGuard.unresolved_money?(order)
  end

  def self.held?(record)
    if record.is_a?(Order)
      return true if LegalHold.for_order?(record)

      return reconciliation_digests_for_orders([record]).any? { |delivery| held?(delivery) }
    end
    return LegalHold.for_user?(record) if record.is_a?(User)
    if record.is_a?(FeeChange)
      return true if record.notices.any? { |notice| held?(notice) }
    end
    if record.is_a?(Organization)
      return LegalHold.active.exists?(scope_type: "organization", scope_value: record.id.to_s)
    end
    if record.is_a?(Event)
      return LegalHold.active.where(scope_type: "event", scope_value: record.id.to_s)
        .or(LegalHold.active.where(scope_type: "organization", scope_value: record.organization_id.to_s)).exists?
    end
    if record.is_a?(RosterParticipant)
      hold_subject = RosterImports::IndividualEraser::ParticipantHoldSubject.new(
        event_id: record.event_id,
        email: record.contact_email,
        contact_hold_state: record.contact_hold_state,
        contact_hold_digest: record.contact_hold_digest
      )
      return RosterImports::LegalHoldGuard.subject_scope_held?(
        organization_id: record.organization_id,
        event_id: record.event_id,
        order_id: record.active_order_id,
        emails: [record.contact_email].compact,
        rows: [hold_subject]
      )
    end

    scopes = []
    scopes << ["organization", record.organization_id.to_s] if record.respond_to?(:organization_id) && record.organization_id
    if record.respond_to?(:organization_membership) && record.organization_membership&.organization_id
      scopes << ["organization", record.organization_membership.organization_id.to_s]
    end
    if record.respond_to?(:audience_mailing) && record.audience_mailing&.organization_id
      scopes << ["organization", record.audience_mailing.organization_id.to_s]
    end
    scopes << ["event", record.event_id.to_s] if record.respond_to?(:event_id) && record.event_id
    scopes << ["order", record.order_id.to_s] if record.respond_to?(:order_id) && record.order_id
    scopes << ["user", record.user_id.to_s] if record.respond_to?(:user_id) && record.user_id
    scopes << ["user", record.actor_user_id.to_s] if record.respond_to?(:actor_user_id) && record.actor_user_id
    scopes << ["user", record.requested_by_id.to_s] if record.respond_to?(:requested_by_id) && record.requested_by_id
    scopes << ["user", record.holder_user_id.to_s] if record.respond_to?(:holder_user_id) && record.holder_user_id
    scopes << ["user", record.author_user_id.to_s] if record.respond_to?(:author_user_id) && record.author_user_id
    scopes << ["user", record.accepted_by_user_id.to_s] if record.respond_to?(:accepted_by_user_id) && record.accepted_by_user_id
    scopes << ["user", record.initiated_by_user_id.to_s] if record.respond_to?(:initiated_by_user_id) && record.initiated_by_user_id
    scopes << ["user", record.created_by_id.to_s] if record.respond_to?(:created_by_id) && record.created_by_id
    scopes << ["user", record.created_by_user_id.to_s] if record.respond_to?(:created_by_user_id) && record.created_by_user_id
    scopes << ["user", record.revoked_by_user_id.to_s] if record.respond_to?(:revoked_by_user_id) && record.revoked_by_user_id
    scopes << ["user", record.owner_id.to_s] if record.respond_to?(:owner_id) && record.owner_id
    %i[email buyer_email requester_email recipient recipient_email holder_email email_opted_in_address
      signing_link_recipient_email].each do |field|
      scopes << ["buyer_email", record.public_send(field).to_s.downcase] if
        record.respond_to?(field) && record.public_send(field).present?
    end
    return true if scopes.any? { |type, value| LegalHold.active.exists?(scope_type: type, scope_value: value) }

    return held?(record.event) if record.is_a?(OrganizerSalesExportRequest)
    if record.is_a?(AuditLog)
      subject = record.auditable
      return held?(subject) if subject
    end
    if record.respond_to?(:privacy_request) && record.privacy_request
      return true if held?(record.privacy_request)
    end
    if record.is_a?(MessageDelivery) && record.template == "refund_reconciliation_digest"
      references = Array(record.metadata["items"]).filter_map { |item| item["order_reference"] }
      return true if Order.where(reference: references).includes(:event).any? { |order| LegalHold.for_order?(order) }
    end
    related = record.order if record.respond_to?(:order)
    related ||= record.ticket&.order if record.respond_to?(:ticket)
    related ||= record.payment&.order if record.respond_to?(:payment)
    related ||= record.payment_event&.payment&.order if record.respond_to?(:payment_event)
    related ||= record.order_item&.order if record.respond_to?(:order_item)
    if record.respond_to?(:message_delivery) && record.message_delivery
      return true if held?(record.message_delivery)
    end
    return true if related && LegalHold.for_order?(related)

    if record.is_a?(WebhookEvent)
      return true if PaymentEvent.where(webhook_event_id: record.id).includes(payment: :order)
        .any? { |payment_event| payment_event.payment&.order && LegalHold.for_order?(payment_event.payment.order) }
    end

    event = record.event if record.respond_to?(:event)
    event ||= record.ticket&.event if record.respond_to?(:ticket)
    return false unless event

    LegalHold.active.where(scope_type: "organization", scope_value: event.organization_id.to_s)
      .or(LegalHold.active.where(scope_type: "event", scope_value: event.id.to_s)).exists?
  end

  def self.anonymize!(record)
    ensure_destructive_enabled!
    case record
    when Order then anonymize_order!(record)
    when Payout
      Payout.where(id: record.id).update_all(failure_message: nil, payee_snapshot: {},
        tax_information_snapshot: {}, tax_information_tin: "[redacted]",
        withholding_reason: nil, withholding_override_reason: nil,
        retention_anonymized_at: Time.current, updated_at: Time.current)
    when OrganizerTaxInformation
      record.update_columns(tin: "[redacted]", tin_last_four: "XXXX", legal_name: "[redacted]",
        business_name: nil, mailing_address: "[redacted]", signer_name: "[redacted]",
        backup_withholding_reason: nil, irs_validation_document_reference: nil,
        tin_digest: nil, validation_identity_digest: nil, tin_match_identity_digest: nil,
        b_notice_identity_digest: nil,
        retention_anonymized_at: Time.current, updated_at: Time.current)
    when AuditLog
      AuditLog.redact!(AuditLog.where(id: record.id), { ip_address: nil, before_data: {}, after_data: {}, metadata: {},
        retention_anonymized_at: Time.current, updated_at: Time.current })
    when MessageDelivery
      anonymize_message_delivery!(record, clear_digests: true)
    when MessageProviderEvent
      anonymize_message_provider_event_locked!(record, stamp_retention: true)
    when WaiverSigningLink
      WaiverSigningLink.where(id: record.id).update_all(
        recipient_email: "deleted+waiver-link-#{record.id}@privacy.invalid",
        participant_name: nil,
        retention_anonymized_at: Time.current,
        updated_at: Time.current
      )
    when RosterParticipant
      RosterParticipantAlias.where(roster_participant_id: record.id).delete_all
      RosterParticipant.where(id: record.id).update_all(
        display_name: nil,
        academy: nil,
        division: nil,
        asjjf_member_id: nil,
        asjjf_gi_registration_number: nil,
        asjjf_no_gi_registration_number: nil,
        contact_email: nil,
        contact_hold_state: "absent",
        contact_hold_digest: nil,
        retention_anonymized_at: Time.current,
        updated_at: Time.current
      )
    else
      if record.is_a?(PrivacyRequest) && (record.unresolved_external_cleanup? || record.external_cleanup_lease_active?)
        Rails.logger.info("[DataRetention] skipped privacy_requests record with unresolved external cleanup")
        return false
      end

      fields = schedule.fetch(record.class.table_name).fetch("pii_columns")
      attrs = fields.to_h do |field|
        column = record.class.columns_hash.fetch(field)
        [field, column.type == :jsonb ? (field == "verified_emails" ? [] : {}) :
          (column.null ? nil : "[redacted]")]
      end
      if record.is_a?(PrivacyRequest) && record.guest_order_request? && record.executed_at.nil?
        attrs["requester_email"] = "deleted+request-#{record.id}@privacy.invalid"
        attrs["guest_challenge_expires_at"] = nil
      end
      attrs[:retention_anonymized_at] = Time.current if record.has_attribute?(:retention_anonymized_at)
      attrs[:updated_at] = Time.current if record.has_attribute?(:updated_at)
      record.class.where(id: record.id).update_all(attrs) if attrs.any?
    end
  end

  def self.pending_order_purgeable?(order)
    return false unless order.pending? || order.expired?
    return false if RetentionGuard.protected?(order)
    return false if ORDER_PROVIDER_REFERENCES.any? { |column| order.public_send(column).present? }
    return false if order.payments.exists? || order.refunds.exists? || order.disputes.exists? ||
      order.tickets.exists? || PrivacyRequest.where(order_id: order.id).exists? ||
      AuditLog.where(auditable_type: "Order", auditable_id: order.id).exists? ||
      CardPresentPaymentAttempt.where(order_id: order.id).exists? ||
      LiveMoneyProofAuthorization.where(order_id: order.id).exists? ||
      FeeComponent.where(order_id: order.id).exists? ||
      MessageDelivery.where(order_id: order.id).exists?
    # CheckoutAttempt is a permanent retry tombstone. A still-active lease may
    # have no order_id yet, so also fence the digest carried by the order.
    return false if CheckoutAttempt.where(order_id: order.id).exists?
    return false if order.checkout_key_digest.present? &&
      CheckoutAttempt.where(checkout_key_digest: order.checkout_key_digest).exists?
    return false if PaymentEvent.joins(:payment).where(payments: { order_id: order.id }).exists?
    return false if WebhookEvent.where("payload::text LIKE ? OR payload::text LIKE ?",
      "%#{order.reference}%", "%#{order.id}%").exists?
    return false if MessageProviderEvent.joins(:message_delivery)
      .where(message_deliveries: { order_id: order.id }).exists?
    return false if MessageProviderEvent.where("payload::text LIKE ? OR payload::text LIKE ?",
      "%#{order.reference}%", "%#{order.id}%").exists?

    item_ids = OrderItem.where(order_id: order.id).select(:id)
    return false if PayoutLineAllocation.where(order_item_id: item_ids).exists?
    purge_scopes = [SeatHold.where(order_item_id: item_ids), CatalogItemHold.where(order_item_id: item_ids),
      InventoryHold.where(order_id: order.id), SeatHoldSession.where(order_id: order.id),
      PromoRedemption.where(order_id: order.id), ReferralAttribution.where(order_id: order.id),
      AcquisitionAttribution.where(order_id: order.id), MarketplaceFunnelEvent.where(order_id: order.id),
      OrderItem.where(order_id: order.id)]
    return false if purge_scopes.any? { |scope| scope.find_each.any? { |child| RetentionGuard.protected?(child) } }

    connection = ActiveRecord::Base.connection
    connection.data_sources.each do |table|
      next if %w[schema_migrations ar_internal_metadata].include?(table)

      connection.foreign_keys(table).select { |key| key.to_table == "orders" }.each do |key|
        next if PENDING_ORDER_CHILDREN.include?(table)

        return false if connection.select_value(<<~SQL.squish)
          SELECT 1 FROM #{connection.quote_table_name(table)}
          WHERE #{connection.quote_column_name(key.column)} = #{connection.quote(order.id)} LIMIT 1
        SQL
      end
    end
    true
  end

  def self.delete_pending_order!(order)
    ensure_destructive_enabled!
    LegalHold.with_retention_lock do
      Order.transaction do
        order.event.organization.with_lock do
          order.event.with_lock do
            order.lock!
            ensure_destructive_enabled!
            if RetentionGuard.protected?(order)
              Rails.logger.info("[DataRetention] skipped protected orders record")
              return false
            end
            return false unless pending_order_purgeable?(order)

            item_ids = OrderItem.where(order_id: order.id).select(:id)
            [SeatHold.where(order_item_id: item_ids), CatalogItemHold.where(order_item_id: item_ids),
              InventoryHold.where(order_id: order.id), SeatHoldSession.where(order_id: order.id),
              PromoRedemption.where(order_id: order.id), ReferralAttribution.where(order_id: order.id),
              AcquisitionAttribution.where(order_id: order.id), MarketplaceFunnelEvent.where(order_id: order.id),
              OrderItem.where(order_id: order.id)].each do |scope|
              scope.find_each do |child|
                child.with_lock do
                  ensure_destructive_enabled!
                  raise Protected if RetentionGuard.protected?(child)

                  child.delete
                end
              end
            end
            raise Protected if RetentionGuard.protected?(order)

            ensure_destructive_enabled!
            order.delete
            true
          end
        end
      end
    end
  rescue Protected
    Rails.logger.info("[DataRetention] skipped protected pending-order child record")
    false
  end
end

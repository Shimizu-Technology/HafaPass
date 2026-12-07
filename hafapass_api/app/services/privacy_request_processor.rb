# frozen_string_literal: true

class PrivacyRequestProcessor
  class Blocked < StandardError; end
  Plan = Data.define(:orders, :ticket_ids, :response_order_ids, :response_ticket_ids, :response_ids, :delivery_ids,
    :wallet_pass_ids, :order_note_ids, :event_note_ids, :audit_ids, :recipient_delivery_ids, :metadata_delivery_ids)

  CONFIRMATION_CLEANUP_MANUAL_STEP = "Confirmation delivery redaction"
  PROTECTED_CONFIRMATION_MANUAL_STEP = "Protected confirmation delivery"
  UNREADABLE_RECIPIENT_DELIVERY_MANUAL_STEP = "Unreadable recipient delivery redaction"
  CONFIRMATION_CLEANUP_PHASE = "confirmation_cleanup"
  PROTECTED_EXECUTION_PHASE = "protected_execution"
  PROTECTED_CLEANUP_PHASE = "protected_confirmation_cleanup"
  SAFE_EXECUTION_AUDIT_PHASES = [
    CONFIRMATION_CLEANUP_PHASE,
    PROTECTED_EXECUTION_PHASE,
    PROTECTED_CLEANUP_PHASE
  ].freeze
  SAFE_EXECUTION_HOLD_REASONS = %w[legal_hold protected_record].freeze
  SAFE_EXECUTION_EXEMPTIONS = %w[signed_waiver_legal_claims].freeze
  SAFE_EXECUTION_MANUAL_STEPS = [
    CONFIRMATION_CLEANUP_MANUAL_STEP,
    PROTECTED_CONFIRMATION_MANUAL_STEP,
    UNREADABLE_RECIPIENT_DELIVERY_MANUAL_STEP,
    "Confirmation email",
    "S3 upload deletion",
    "Protected S3 upload",
    "Clerk user deletion"
  ].freeze
  SAFE_EXECUTION_AUDIT_METADATA_KEYS = %w[
    kind
    status
    phase
    protected_by_legal_hold
    hold_reason
    order_count
    retained_waiver_acceptances
    exemptions
    manual_steps
    pending_confirmation_redaction_delivery_ids
    redacted_delivery_ids
    protected_delivery_ids
    unreadable_recipient_delivery_ids
  ].freeze
  EXPORT_PRIVACY_REQUEST_FIELDS = %w[
    id
    kind
    status
    user_id
    order_id
    requester_email
    verified_by_id
    verified_at
    executed_by_id
    executed_at
    created_at
    updated_at
    retention_anonymized_at
    verified_emails
  ].freeze
  CONFIRMATION_HANDOFF_LEASE = 2.minutes
  # MessageDeliveryJob uses `retry_on StandardError, wait: :polynomially_longer, attempts: 5`
  # (~6 minutes of total backoff plus jitter and execution time). Bound deferral on
  # failed confirmations both by live pending retry execution and a hard finite ceiling
  # so exhausted pre-claim failures or orphaned queue rows can never defer PII redaction
  # indefinitely.
  CONFIRMATION_FAILED_RETRY_HORIZON = 15.minutes
  CONFIRMATION_FAILED_MAX_AGE = 30.minutes
  CONFIRMATION_CLEANUP_MIN_RETRY_BACKOFF = 10.seconds
  CONFIRMATION_CLEANUP_FAILED_BASE_BACKOFF = 15.seconds
  CONFIRMATION_CLEANUP_FAILED_MAX_BACKOFF = 60.seconds

  def self.solid_queue_message_delivery_adapter?
    RuntimeConfiguration.solid_queue? &&
      MessageDeliveryJob.queue_adapter.is_a?(ActiveJob::QueueAdapters::SolidQueueAdapter)
  end

  def self.live_solid_queue_delivery_jobs
    SolidQueue::Job.where(class_name: "MessageDeliveryJob", finished_at: nil)
      .where.not(id: SolidQueue::FailedExecution.select(:job_id))
      .where(<<~SQL.squish)
        EXISTS (SELECT 1 FROM solid_queue_scheduled_executions WHERE solid_queue_scheduled_executions.job_id = solid_queue_jobs.id)
        OR EXISTS (SELECT 1 FROM solid_queue_ready_executions WHERE solid_queue_ready_executions.job_id = solid_queue_jobs.id)
        OR EXISTS (SELECT 1 FROM solid_queue_claimed_executions WHERE solid_queue_claimed_executions.job_id = solid_queue_jobs.id)
        OR EXISTS (SELECT 1 FROM solid_queue_blocked_executions WHERE solid_queue_blocked_executions.job_id = solid_queue_jobs.id)
      SQL
  end

  def self.pending_test_adapter_delivery_ids
    adapter = MessageDeliveryJob.queue_adapter
    return [] unless adapter.is_a?(ActiveJob::QueueAdapters::TestAdapter)

    adapter.enqueued_jobs.filter_map do |entry|
      next unless entry[:job] == MessageDeliveryJob || entry["job_class"] == "MessageDeliveryJob"

      first_arg = Array(entry[:args] || entry["arguments"]).first
      Integer(first_arg, exception: false)
    end.uniq
  end

  def self.confirmation_retry_within_horizon?(delivery, now: Time.current)
    last_failure_at = delivery.failed_at || delivery.updated_at || delivery.created_at
    created_at = delivery.created_at || now
    return false if last_failure_at.nil?

    last_failure_at > now - CONFIRMATION_FAILED_RETRY_HORIZON &&
      created_at > now - CONFIRMATION_FAILED_MAX_AGE
  end

  def self.confirmation_retry_horizon_deadline(delivery, now: Time.current)
    last_failure_at = delivery.failed_at || delivery.updated_at || delivery.created_at || now
    created_at = delivery.created_at || now
    [last_failure_at + CONFIRMATION_FAILED_RETRY_HORIZON, created_at + CONFIRMATION_FAILED_MAX_AGE].min
  end

  def self.pending_delivery_retry_info(delivery, now: Time.current)
    adapter = MessageDeliveryJob.queue_adapter
    if solid_queue_message_delivery_adapter?
      live_jobs = live_solid_queue_delivery_jobs
        .where("solid_queue_jobs.arguments::jsonb -> 'arguments' = ?::jsonb", [delivery.id].to_json)
      return { pending: false, scheduled_at: nil } unless live_jobs.exists?

      scheduled_at = live_jobs
        .joins("LEFT OUTER JOIN solid_queue_scheduled_executions ON solid_queue_scheduled_executions.job_id = solid_queue_jobs.id")
        .pick(Arel.sql("MIN(COALESCE(solid_queue_scheduled_executions.scheduled_at, solid_queue_jobs.scheduled_at))"))
      return { pending: true, scheduled_at: scheduled_at }
    end

    if adapter.is_a?(ActiveJob::QueueAdapters::TestAdapter)
      matches = adapter.enqueued_jobs.select do |entry|
        (entry[:job] == MessageDeliveryJob || entry["job_class"] == "MessageDeliveryJob") &&
          Array(entry[:args] || entry["arguments"]).first == delivery.id
      end
      return { pending: false, scheduled_at: nil } if matches.empty?

      earliest_at = matches.filter_map do |entry|
        raw_at = entry[:at] || entry["at"]
        raw_at.is_a?(Numeric) ? Time.zone.at(raw_at) : raw_at
      end.min
      return { pending: true, scheduled_at: earliest_at }
    end

    if defined?(ActiveJob::QueueAdapters::InlineAdapter) && adapter.is_a?(ActiveJob::QueueAdapters::InlineAdapter)
      return { pending: false, scheduled_at: nil }
    end

    # Non-SolidQueue async adapter (e.g., Sidekiq): cannot inspect queue rows in SQL,
    # so rely on the finite horizon check in callers.
    { pending: true, scheduled_at: nil }
  end

  def self.finish_confirmation_cleanup!(privacy_request, schedule_retry: true,
    current_active_job_id: nil, current_provider_job_id: nil)
    new(privacy_request).finish_confirmation_cleanup!(
      schedule_retry: schedule_retry,
      current_active_job_id: current_active_job_id,
      current_provider_job_id: current_provider_job_id
    )
  end

  def initialize(privacy_request)
    @request = privacy_request
    @post_erasure_external_manual_steps = []
  end

  def orders
    @orders ||= if @request.user_id
      Order.where(user_id: @request.user_id).or(
        Order.where(user_id: nil).where("lower(buyer_email) IN (?)", buyer_emails)).order(:id).to_a
    else
      [@request.order].compact
    end
  end

  def buyer_emails
    @buyer_emails ||= (Array(@request.verified_emails) + [@request.requester_email]).compact
      .map(&:downcase).uniq
  end

  def buyer_owned?(order)
    buyer_emails.include?(order.buyer_email.to_s.downcase)
  end

  def related_privacy_requests
    emails = buyer_emails.reject { |email| confirmation_recipient_scrubbed?(email) }
    scope = emails.any? ? PrivacyRequest.where("lower(requester_email) IN (?)", emails) : PrivacyRequest.none
    @request.user_id ? scope.or(PrivacyRequest.where(user_id: @request.user_id)) : scope
  end

  def plan
    @plan ||= begin
      selected_orders = orders
      selected_tickets = selected_orders.flat_map do |order|
        order.tickets.select do |ticket|
          !ticket.transferred_away_from?(order) &&
            (ticket.holder_email.present? ? buyer_emails.include?(ticket.holder_email.downcase) :
              ((@request.user_id && ticket.holder_user_id == @request.user_id) ||
              (buyer_owned?(order) && ticket.holder_email.blank? && ticket.holder_user_id.nil? &&
                (ticket.attendee_email.blank? || buyer_emails.include?(ticket.attendee_email.downcase)))))
        end
      end
      ticket_ids = selected_tickets.map(&:id)
      order_note_ids = selected_orders.to_h do |order|
        ids = selected_tickets.select { |ticket| ticket.order_id == order.id }.map(&:id)
        notes = SupportNote.where(order_id: order.id, ticket_id: buyer_owned?(order) ? [nil, *ids] : ids)
          .or(SupportNote.where(ticket_id: ids))
        [order.id, notes.pluck(:id)]
      end
      response_order_ids = selected_orders.filter_map do |order|
        order.id if buyer_owned?(order) &&
          order.tickets.count == selected_tickets.count { |ticket| ticket.order_id == order.id }
      end
      # Per-ticket answers describe one attendee: only the requester's, never
      # a ticket since transferred away or one naming another attendee's email.
      # Order-wide answers keep the all-tickets rule above.
      response_tickets = selected_orders.flat_map do |order|
        order.tickets.select do |ticket|
          !ticket.transferred_away_from?(order) && DataRetention.attendee_answers_owned?(ticket, buyer_emails) &&
            (ticket_ids.include?(ticket.id) || buyer_emails.include?(ticket.attendee_email.to_s.downcase))
        end
      end
      response_ticket_ids = response_tickets.map(&:id)
      response_ids = RegistrationResponse.where(order_id: response_order_ids, ticket_id: nil)
        .or(RegistrationResponse.where(order_id: selected_orders.map(&:id), ticket_id: response_ticket_ids)).pluck(:id)
      order_ids = selected_orders.map(&:id)
      owned_order_ids = selected_orders.select { |order| buyer_owned?(order) }.map(&:id)
      delivery_ids = MessageDelivery.where(order_id: owned_order_ids, ticket_id: [nil, *ticket_ids])
        .or(MessageDelivery.where(ticket_id: ticket_ids)).pluck(:id)
      fragments = personal_tokens
      note_ids = if fragments.any?
        condition = fragments.map { "body ILIKE ?" }.join(" OR ")
        patterns = fragments.map { |value| "%#{ActiveRecord::Base.sanitize_sql_like(value)}%" }
        matched = SupportNote.where(event_id: selected_orders.map(&:event_id), order_id: nil, ticket_id: nil)
          .where(condition, *patterns)
        matched = matched.or(SupportNote.where(author_user_id: @request.user_id)) if @request.user_id
        matched.select { |note| (@request.user_id && note.author_user_id == @request.user_id) ||
          contains_personal_token?(note.body, fragments) }.map(&:id)
      else
        []
      end
      audit = AuditLog.where(auditable_type: "Order", auditable_id: owned_order_ids)
      audit = audit.or(AuditLog.where(auditable_type: "User", auditable_id: @request.user_id)) if @request.user_id
      audit = audit.or(AuditLog.where(auditable_type: "Ticket", auditable_id: ticket_ids))
      request_ids = related_privacy_requests.pluck(:id)
      audit = audit.or(AuditLog.where(auditable_type: "PrivacyRequest", auditable_id: request_ids))
      audit = audit.or(DataRetention.reconciliation_audits_for_orders(owned_order_ids))
      email_patterns = buyer_emails.map { |email| "%#{ActiveRecord::Base.sanitize_sql_like(email)}%" }
      audit_patterns = personal_tokens.map { |value| "%#{ActiveRecord::Base.sanitize_sql_like(value)}%" }
      audit_condition = audit_patterns.map do
        "metadata::text ILIKE ? OR before_data::text ILIKE ? OR after_data::text ILIKE ?"
      end.join(" OR ")
      matched_audit_ids = AuditLog.where(audit_condition, *audit_patterns.flat_map { |pattern| [pattern] * 3 })
        .select { |entry| contains_personal_token?([entry.metadata, entry.before_data, entry.after_data].to_json,
          personal_tokens) }.map(&:id)
      audit = audit.or(AuditLog.where(id: matched_audit_ids))
      metadata_condition = email_patterns.map { "metadata::text ILIKE ?" }.join(" OR ")
      Plan.new(orders: selected_orders, ticket_ids: ticket_ids, response_order_ids: response_order_ids,
        response_ticket_ids: response_ticket_ids, response_ids: response_ids,
        delivery_ids: delivery_ids, wallet_pass_ids: WalletPass.where(ticket_id: ticket_ids).pluck(:id),
        order_note_ids: order_note_ids, event_note_ids: note_ids, audit_ids: audit.pluck(:id),
        recipient_delivery_ids: MessageDelivery.where("lower(recipient) IN (?)", buyer_emails)
          .where.not(template: "privacy_request_confirmation").pluck(:id),
        metadata_delivery_ids: (MessageDelivery.where(metadata_condition, *email_patterns).pluck(:id) |
          DataRetention.reconciliation_digests_for_orders(selected_orders.select { |order| buyer_owned?(order) }).pluck(:id)))
    end
  end

  def blockers
    items = []
    items << "A legal hold covers the account" if @request.user && LegalHold.for_user?(@request.user)
    if LegalHold.active.exists?(scope_type: "buyer_email", scope_value: @request.requester_email.downcase)
      items << "A legal hold covers the verified email address"
    end
    if @request.user && (@request.user.admin? || @request.user.support?)
      items << "Transfer the platform role before deleting this account"
    end
    orders.each do |order|
      items << "Order #{order.reference} is under legal hold" if LegalHold.for_order?(order)
      if DataRetention.reconciliation_digests_for_orders([order]).any? { |delivery| RetentionGuard.protected?(delivery) }
        items << "A hold or unresolved money covers a refund reconciliation digest for order #{order.reference}"
      end
      items << "Order #{order.reference} has an open dispute, pending refund, or pending payout" if
        DataRetention.unresolved_money?(order)
      items << "Order #{order.reference} has tickets for an upcoming event" if
        order.event.starts_at && order.event.starts_at > Time.current && order.tickets.exists?
    end
    if @request.user && OrganizationMembership.where(user_id: @request.user.id).effective.exists?
      items << "The organizer account has an active organization role; transfer or close it first"
    end
    if @request.user
      linked = [EventFavorite, OrganizerFollow, EventReminder, ImageUploadReceipt]
      held_activity = linked.any? do |model|
        model.where(user_id: @request.user_id).find_each.any? { |record| DataRetention.held?(record) }
      end
      items << "A legal hold covers saved activity or an upload" if held_activity
    end
    candidate_delivery_ids = (plan.delivery_ids | plan.recipient_delivery_ids | plan.metadata_delivery_ids).uniq
    if candidate_delivery_ids.any? &&
        MessageDelivery.where(id: candidate_delivery_ids).where("send_lease_expires_at > ?", Time.current).exists?
      items << "An email delivery is currently in flight; retry after it settles"
    end
    items.uniq
  end

  def preview
    order_ids = orders.map(&:id)
    ticket_ids = plan.ticket_ids
    payment_ids = Payment.where(order_id: order_ids).pluck(:id)
    delivery_ids = plan.delivery_ids
    removable = @request.user ? {
      saved_events: EventFavorite.where(user_id: @request.user_id).count,
      organizer_follows: OrganizerFollow.where(user_id: @request.user_id).count,
      reminders: EventReminder.where(user_id: @request.user_id).count,
      uploads: ImageUploadReceipt.where(user_id: @request.user_id).count,
      wallet_passes: plan.wallet_pass_ids.size,
      clerk_identity: @request.user.clerk_id.present? ? 1 : 0
    } : { wallet_passes: plan.wallet_pass_ids.size }
    {
      blockers: blockers,
      dry_run: DataRetention.dry_run?,
      deletion_disabled: DataRetention.dry_run?,
      retained: [
        { table: "orders", count: orders.count,
          action: "anonymize", reason: "Seven-year accounting and tax record, then money rows remain" },
        { table: "payments", count: Payment.where(order_id: order_ids).count,
          action: "anonymize", reason: "Keep amount and provider reference; clear provider payload" },
        { table: "refunds", count: Refund.where(order_id: order_ids).count,
          action: "anonymize", reason: "Keep amount and status; clear provider payload" },
        { table: "cancellation refund items", count: EventCancellationRefundItem.where(order_id: order_ids).count,
          action: "anonymize", reason: "Keep amount and status; clear error details" },
        { table: "disputes", count: Dispute.where(order_id: order_ids).count,
          action: "anonymize", reason: "Keep dispute amount and status; clear provider payload" },
        { table: "tickets", count: ticket_ids.size,
          action: "anonymize", reason: "Preserve admission evidence without attendee details" },
        { table: "registration responses", count: plan.response_ids.size,
          action: "anonymize", reason: "Keep question and acceptance evidence; clear answers" },
        { table: "signed waiver records", count: WaiverAcceptance.where(order_id: order_ids, ticket_id: [nil, *ticket_ids]).count,
          action: "keep", reason: "Retained under legal-claims exemption for seven years after the year signed" },
        { table: "message deliveries", count: delivery_ids.size,
          action: "anonymize", reason: "Keep send outcome; clear recipient and body" },
        { table: "message provider events", count: MessageProviderEvent.where(message_delivery_id: delivery_ids).count,
          action: "anonymize", reason: "Keep delivery evidence; clear payload" },
        { table: "payment events and webhooks", count: PaymentEvent.where(payment_id: payment_ids).count,
          action: "anonymize", reason: "Keep event type and amount; clear payload" },
        { table: "fees and reconciliation", count: FeeComponent.where(order_id: order_ids).count +
          ReconciliationException.where(order_id: order_ids).count,
          action: "anonymize", reason: "Keep amounts and status; clear free-form details" },
        { table: "card-present attempts", count: CardPresentPaymentAttempt.where(order_id: order_ids).count,
          action: "anonymize", reason: "Keep payment amount and status; clear provider response" },
        { table: "ticket transfers and admission", count: TicketTransfer.where(ticket_id: ticket_ids).count +
          AdmissionAction.where(ticket_id: ticket_ids).count,
          action: "anonymize", reason: "Keep admission outcome; clear attendee and recipient details" },
        { table: "guest list, registration and support", count: GuestListEntry.where(order_id: order_ids).count +
          plan.order_note_ids.values.sum(&:size),
          action: "anonymize", reason: "Keep operational history; clear personal content" },
        { table: "marketing withdrawal proof", count: MarketingUnsubscribe.where(
          email: buyer_emails).count,
          action: "keep", reason: "Withdrawal evidence remains for three years" },
        { table: "event-only support notes", count: plan.event_note_ids.size,
          action: "anonymize", reason: "Notes that mention the requester are redacted" },
        { table: "requester audit logs", count: plan.audit_ids.size,
          action: "anonymize", reason: "Requester metadata is redacted" },
        { table: "recipient message metadata", count: (plan.recipient_delivery_ids | plan.metadata_delivery_ids).size,
          action: "anonymize", reason: "Future sends to the deleted address are suppressed" },
        { table: "account and organizer audit links", count: @request.user ? 1 : 0,
          action: "anonymize", reason: "Foreign keys and audit history require a pseudonymous row" }
      ],
      deleted: removable.map { |table, count| { table: table.to_s, count: count, action: "delete",
        reason: "No accounting retention duty" } }
    }
  end

  def export
    {
      generated_at: Time.current.iso8601,
      platform_subscribers: PlatformSubscriber.where(email: buyer_emails).as_json(except: :confirmation_nonce),
      email_consents: EmailConsent.where(email: buyer_emails).as_json,
      email_preferences: EmailPreference.where(email: buyer_emails).as_json,
      audience_recipients: MessageDelivery.where(recipient: buyer_emails).where.not(audience_mailing_id: nil).as_json(
        except: [:outbound_payload, :outbound_wire_body, :encrypted_outbound_payload, :encrypted_outbound_wire_body]),
      account: @request.user&.attributes&.slice("id", "email", "first_name", "last_name", "phone", "created_at"),
      orders: orders.map do |order|
        {
          order: export_fields(order, "id", "reference", "buyer_email", "buyer_name", "buyer_phone",
            "created_at", "completed_at", "status", "subtotal_cents", "service_fee_cents", "total_cents",
            "refund_amount_cents", "marketing_opt_in", "platform_opt_in_at").tap do |attributes|
              attributes.except!("buyer_email", "buyer_name", "buyer_phone", "marketing_opt_in", "platform_opt_in_at") unless buyer_owned?(order)
              attributes["refund_reason"] = order.refund_reason if order.refund_reason.present? && buyer_owned?(order)
            end,
          tickets: order.tickets.filter_map do |ticket|
            if plan.ticket_ids.include?(ticket.id)
              export_fields(ticket, "id", "status", "checked_in_at", "created_at").tap do |fields|
                holder_owned = buyer_emails.include?(ticket.holder_email.to_s.downcase)
                attendee_owned = buyer_emails.include?(ticket.attendee_email.to_s.downcase)
                fields["holder_email"] = ticket.holder_email if holder_owned
                if attendee_owned
                  fields["attendee_email"] = ticket.attendee_email
                  fields["attendee_name"] = ticket.attendee_name
                end
              end
            elsif ticket.transferred?
              { "id" => ticket.id, "status" => "transferred" }
            end
          end,
          registration_responses: RegistrationResponse.where(id: plan.response_ids, order_id: order.id).order(:id)
            .map(&:attributes),
          refunds: order.refunds.map do |refund|
            export_fields(refund, "id", "amount_cents", "currency", "status", "created_at").tap do |fields|
              fields["reason"] = refund.reason if buyer_owned?(order) &&
                (refund.requested_by_id.nil? || refund.requested_by_id == @request.user_id)
            end
          end,
          disputes: order.disputes.map do |dispute|
            export_fields(dispute, "id", "amount_cents", "currency", "status", "created_at").tap do |fields|
              fields["reason"] = dispute.reason if buyer_owned?(order)
            end
          end
        }
      end,
      memberships: @request.user ? OrganizationMembership.where(user_id: @request.user_id).map(&:attributes) : [],
      organizer_profiles: @request.user ? OrganizerProfile.where(user_id: @request.user_id).map(&:attributes) : [],
      saved_events: @request.user ? EventFavorite.where(user_id: @request.user_id).map(&:attributes) : [],
      organizer_follows: @request.user ? OrganizerFollow.where(user_id: @request.user_id).map(&:attributes) : [],
      event_reminders: @request.user ? EventReminder.where(user_id: @request.user_id).map(&:attributes) : [],
      image_uploads: @request.user && !@request.user.clerk_id.to_s.start_with?("deleted-user-") ?
        ImageUploadReceipt.where(user_id: @request.user_id).map do |upload|
          export_fields(upload, "id", "organization_id", "event_id", "public_url", "completed_at", "created_at")
        end : [],
      marketing_withdrawals: MarketingUnsubscribe.where(email: buyer_emails).map(&:attributes),
      privacy_requests: @request.user ? PrivacyRequest.where(user_id: @request.user_id).map do |item|
        item.attributes.slice(*EXPORT_PRIVACY_REQUEST_FIELDS)
      end : [@request.attributes.slice(*EXPORT_PRIVACY_REQUEST_FIELDS)]
    }
  end

  def retry_external_cleanup!(actor:, request: nil)
    PrivacyExternalCleanupSettler.retry!(privacy_request: @request, actor: actor, request: request)
  end

  def execute!(actor:, request: nil, confirm_dry_run: false)
    return preview if DataRetention.dry_run?

    raise Blocked, "Verify the requester before executing" unless @request.verified?
    raise Blocked, "The request has already been completed" if @request.executed_at?
    if @request.kind == "deletion" && blockers.any?
      raise Blocked, blockers.join("; ")
    end

    if @request.kind == "access"
      update_request_unless_protected!(
        status: "completed",
        executed_by: actor,
        executed_at: Time.current,
        result: { export_available_until: 7.days.from_now.iso8601 },
        validate_execution: true
      )
      begin
        EmailService.send_privacy_request_confirmation_async(@request)
      rescue StandardError
        record_confirmation_email_manual_step!(mark_cleanup_pending: false)
      end
      AuditLogger.record!(action: "privacy_request.executed", auditable: @request, actor: actor,
        metadata: { kind: @request.kind, status: @request.status, order_count: orders.count }, request: request)
      return @request
    end

    handoff_state = execute_deletion!(actor)
    return @request.reload if handoff_state == :handoff_lost

    if handoff_state != :protected
      delivery = begin
        handoff_deletion_confirmation!(order_count: orders.count)
      rescue StandardError
        release_confirmation_handoff_lease!
        raise
      end
      return @request.reload if delivery == :handoff_lost

      if delivery && delivery != :protected
        begin
          MessageDeliveryJob.perform_now(delivery.id)
        rescue StandardError
          recorded = record_confirmation_email_manual_step!(
            mark_cleanup_pending: true,
            pending_delivery_id: delivery&.persisted? ? delivery.id : nil,
            order_count: orders.count
          )
          return @request.reload if recorded == :handoff_lost
        end
      end
    end

    cleanup_redacted_ids = []
    cleanup_failed = false
    begin
      redact_settled_confirmation_deliveries!(redacted_ids_out: cleanup_redacted_ids)
    rescue StandardError => error
      cleanup_failed = true
      Sentry.capture_exception(error, extra: { privacy_request_id: @request.id, phase: "confirmation_cleanup" })
    end

    finalize_synchronous_deletion!(
      actor: actor,
      request: request,
      cleanup_failed: cleanup_failed,
      redacted_ids: cleanup_redacted_ids,
      order_count: orders.count
    )
    @request.reload
  rescue DataRetention::InFlightDelivery => error
    raise Blocked, error.message
  end

  def finish_confirmation_cleanup!(schedule_retry: true, current_active_job_id: nil, current_provider_job_id: nil)
    return { status: :skipped } unless @request.kind == "deletion" && @request.executed_at.present?
    return { status: :skipped } if DataRetention.dry_run?

    handoff = recover_pending_confirmation_handoff!
    return { status: :deferred } if handoff[:status] == :deferred_handoff

    if handoff[:status] == :protected
      return settle_deletion_confirmation!(
        newly_redacted_ids: [],
        schedule_retry: false,
        synchronous: false
      )
    end

    if handoff[:delivery]
      begin
        MessageDeliveryJob.perform_now(handoff[:delivery].id)
      rescue StandardError
        record_confirmation_email_manual_step!(
          mark_cleanup_pending: true,
          pending_delivery_id: handoff[:delivery].persisted? ? handoff[:delivery].id : nil
        )
      end
    end

    redacted_ids_out = []
    begin
      redact_settled_confirmation_deliveries!(redacted_ids_out: redacted_ids_out)
      settle_deletion_confirmation!(
        newly_redacted_ids: redacted_ids_out,
        schedule_retry: schedule_retry,
        synchronous: false,
        current_active_job_id: current_active_job_id,
        current_provider_job_id: current_provider_job_id
      )
    rescue StandardError
      mark_confirmation_cleanup_pending!(schedule_retry: false, redacted_ids: redacted_ids_out)
      raise
    end
  end

  private

  class RelatedLockSetChanged < StandardError; end

  def with_locked_request_and_retention
    LegalHold.with_retention_lock do
      @request.with_lock do
        yield
      end
    end
  end

  def with_locked_settlement_requests
    attempts = 0
    begin
      attempts += 1
      LegalHold.with_retention_lock do
        @request.reload
        reset_derived_state!
        candidate_ids = ([@request.id] + related_privacy_requests.pluck(:id)).uniq.sort
        locked_rows = PrivacyRequest.where(id: candidate_ids).order(:id).lock("FOR UPDATE").to_a
        locked_primary = locked_rows.find { |row| row.id == @request.id } || @request.reload
        @request.attributes = locked_primary.attributes
        @request.clear_changes_information
        reset_derived_state!

        rechecked_ids = ([@request.id] + related_privacy_requests.pluck(:id)).uniq.sort
        extra_ids = (rechecked_ids - candidate_ids).sort
        if extra_ids.any?
          if candidate_ids.empty? || extra_ids.first > candidate_ids.last
            extra_rows = PrivacyRequest.where(id: extra_ids).order(:id).lock("FOR UPDATE").to_a
            locked_rows = (locked_rows + extra_rows).sort_by(&:id)
          else
            raise RelatedLockSetChanged
          end
        end

        related_rows = locked_rows.reject { |row| row.id == @request.id }
        yield(related_rows)
      end
    rescue RelatedLockSetChanged
      raise if attempts >= 3

      retry
    end
  end

  def reset_derived_state!
    @buyer_emails = nil
    @orders = nil
    @plan = nil
    @request.association(:user).reset
    @request.association(:order).reset
  end

  def validate_locked_execution_eligibility!
    if RetentionGuard.protected?(@request)
      Rails.logger.info("[PrivacyRequest] skipped protected privacy_requests record")
      raise Blocked, "A protected request now blocks processing"
    end
    raise Blocked, "The request has already been completed" if @request.executed_at?
    raise Blocked, "Verify the requester before executing" unless @request.verified?
    if confirmation_recipient_scrubbed?(@request.requester_email) || @request.status != "verified"
      raise Blocked, "The request is no longer active or verifiable"
    end

    if @request.user_id.present?
      bound_user = User.find_by(id: @request.user_id)
      if bound_user.nil? || bound_user.clerk_id.to_s.start_with?("deleted-user-")
        raise Blocked, "The bound account is no longer active"
      end
    elsif @request.order_id.present?
      bound_order = Order.find_by(id: @request.order_id)
      raise Blocked, "The bound order is no longer available" unless bound_order

      order_emails = [bound_order.buyer_email, *bound_order.tickets.pluck(:holder_email, :attendee_email).flatten]
        .compact.map { |email| email.to_s.strip.downcase }.reject(&:blank?)
      unless order_emails.intersect?(buyer_emails)
        raise Blocked, "The request no longer matches the bound order identity"
      end
    end
  end

  def handoff_deletion_confirmation!(order_count:)
    delivery = nil
    handoff_state = :ok
    with_locked_request_and_retention do
      if RetentionGuard.protected?(@request)
        Rails.logger.info("[PrivacyRequest] skipped protected privacy_requests record")
        handoff_state = :protected
        next
      end

      current_result = @request.result.is_a?(Hash) ? @request.result.deep_dup : {}
      unless current_result["confirmation_handoff_pending"] == true
        handoff_state = :handoff_lost
        next
      end

      delivery = EmailService.send_privacy_request_confirmation_async(@request)
      targets = @request.external_cleanup_targets.order(:id).to_a
      merged_manual = PrivacyExternalCleanupSettler.recompute_manual_steps(
        current_result: current_result,
        targets: targets
      )
      current_result = current_result.except(
        "confirmation_handoff_pending",
        "confirmation_handoff_lease_expires_at",
        "pending_external_cleanup_steps"
      )
      if merged_manual.any?
        current_result["manual_steps"] = merged_manual
      else
        current_result = current_result.except("manual_steps")
      end
      current_result["confirmation_cleanup_pending"] = true
      current_result["execution_audit_pending"] = true
      current_result["order_count"] = order_count
      if delivery&.persisted? && !confirmation_already_anonymized?(delivery)
        current_result["pending_confirmation_redaction_delivery_ids"] =
          (Array(current_result["pending_confirmation_redaction_delivery_ids"]).map(&:to_i) | [delivery.id]).sort
      end
      handoff_attrs = { result: current_result }
      if targets.any?(&:unresolved?) && @request.external_cleanup_review_at.nil?
        handoff_attrs[:external_cleanup_review_at] = Time.current + PrivacyRequest::EXTERNAL_CLEANUP_REVIEW_WINDOW
      end
      @request.update!(handoff_attrs)
    end
    return handoff_state unless handoff_state == :ok

    delivery
  rescue StandardError
    persisted_delivery = delivery&.persisted? ? delivery :
      MessageDelivery.find_by(idempotency_key: "privacy-confirmation/#{@request.id}")
    recorded = record_confirmation_email_manual_step!(
      mark_cleanup_pending: true,
      pending_delivery_id: persisted_delivery&.id,
      order_count: order_count
    )
    return :handoff_lost if recorded == :handoff_lost
    return :protected if recorded == :protected

    persisted_delivery
  end

  def recover_pending_confirmation_handoff!
    delivery = nil
    outcome = :not_pending
    creating_delivery = false
    with_locked_request_and_retention do
      if RetentionGuard.protected?(@request)
        Rails.logger.info("[PrivacyRequest] skipped protected privacy_requests record")
        outcome = :protected
        next
      end

      current_result = @request.result.is_a?(Hash) ? @request.result.deep_dup : {}
      unless current_result["confirmation_handoff_pending"] == true
        outcome = :not_pending
        next
      end

      if confirmation_handoff_lease_active?(current_result)
        outcome = :deferred_handoff
        next
      end

      targets = @request.external_cleanup_targets.order(:id).to_a
      pending_external_steps = PrivacyExternalCleanupSettler.recompute_pending_external_steps(
        current_result: current_result,
        targets: targets
      )
      manual_steps = PrivacyExternalCleanupSettler.recompute_manual_steps(
        current_result: current_result.merge("manual_steps" => Array(current_result["manual_steps"]) | pending_external_steps),
        targets: targets
      )

      existing_delivery = MessageDelivery.find_by(idempotency_key: "privacy-confirmation/#{@request.id}")
      if existing_delivery
        delivery = existing_delivery
      elsif !confirmation_recipient_scrubbed?(@request.requester_email)
        creating_delivery = true
        delivery = EmailService.send_privacy_request_confirmation_async(@request)
        creating_delivery = false
      else
        manual_steps |= ["Confirmation email"]
      end

      updated_result = current_result.except(
        "confirmation_handoff_pending",
        "confirmation_handoff_lease_expires_at",
        "pending_external_cleanup_steps"
      )
      if manual_steps.any?
        updated_result["manual_steps"] = manual_steps
      else
        updated_result = updated_result.except("manual_steps")
      end
      updated_result["confirmation_cleanup_pending"] = true
      updated_result["execution_audit_pending"] = true
      if delivery&.persisted? && !confirmation_already_anonymized?(delivery)
        updated_result["pending_confirmation_redaction_delivery_ids"] =
          (Array(updated_result["pending_confirmation_redaction_delivery_ids"]).map(&:to_i) | [delivery.id]).sort
      end

      # Keep persisted executed state partially_completed until the final
      # settlement and audit commit atomically together. Also invalidate a
      # stalled initial external cleanup lease so a delayed synchronous worker
      # cannot overwrite recovery or settle after handoff takeover. An
      # operator's manual retry lease is left running.
      recovery_attrs = {
        status: "partially_completed",
        result: updated_result
      }
      if @request.initial_external_cleanup_lease?
        recovery_attrs[:external_cleanup_lease_token] = nil
        recovery_attrs[:external_cleanup_lease_expires_at] = nil
      end
      if targets.any?(&:unresolved?) && @request.external_cleanup_review_at.nil?
        recovery_attrs[:external_cleanup_review_at] = Time.current + PrivacyRequest::EXTERNAL_CLEANUP_REVIEW_WINDOW
      end
      @request.update!(recovery_attrs)
      outcome = :handed_off
    end

    dispatch_delivery = if outcome == :handed_off && delivery&.persisted? &&
        !confirmation_already_anonymized?(delivery) && confirmation_awaiting_delivery?(delivery)
      delivery
    end

    { status: outcome, delivery: dispatch_delivery }
  rescue StandardError
    raise unless creating_delivery

    persisted_delivery = delivery&.persisted? ? delivery :
      MessageDelivery.find_by(idempotency_key: "privacy-confirmation/#{@request.id}")
    recorded = record_confirmation_email_manual_step!(
      mark_cleanup_pending: true,
      pending_delivery_id: persisted_delivery&.id
    )
    return { status: :not_pending, delivery: nil } if recorded == :handoff_lost
    return { status: :protected, delivery: nil } if recorded == :protected

    { status: :handed_off_manual, delivery: nil }
  end

  def release_confirmation_handoff_lease!(manual: [], remaining_external_steps: nil)
    with_locked_request_and_retention do
      if RetentionGuard.protected?(@request)
        Rails.logger.info("[PrivacyRequest] skipped protected privacy_requests record")
        next
      end

      current_result = @request.result.is_a?(Hash) ? @request.result.deep_dup : {}
      next unless current_result["confirmation_handoff_pending"] == true

      updated_result = current_result.except("confirmation_handoff_lease_expires_at")
      if manual.any?
        updated_result["manual_steps"] = Array(updated_result["manual_steps"]) | manual.uniq
      end
      unless remaining_external_steps.nil?
        cleaned_steps = Array(remaining_external_steps).map(&:to_s).reject(&:blank?).uniq
        if cleaned_steps.any?
          updated_result["pending_external_cleanup_steps"] = cleaned_steps
        else
          updated_result = updated_result.except("pending_external_cleanup_steps")
        end
      end
      @request.update!(status: "partially_completed", result: updated_result)
    end
  rescue StandardError => release_error
    Rails.logger.error(
      "[PrivacyRequest] Failed to release confirmation handoff lease request=#{@request.id}: #{release_error.class}"
    )
  end

  def confirmation_handoff_lease_active?(result, now: Time.current)
    raw_expires_at = result["confirmation_handoff_lease_expires_at"]
    return false if raw_expires_at.blank?

    Time.iso8601(raw_expires_at.to_s) > now
  rescue ArgumentError
    false
  end

  def confirmation_recipient_scrubbed?(email)
    normalized = email.to_s.strip.downcase
    normalized.blank? || normalized.end_with?("@privacy.invalid")
  end

  def record_confirmation_email_manual_step!(mark_cleanup_pending:, pending_delivery_id: nil, order_count: nil)
    outcome = :recorded
    with_locked_request_and_retention do
      if RetentionGuard.protected?(@request)
        Rails.logger.info("[PrivacyRequest] skipped protected privacy_requests record")
        outcome = :protected
        next
      end
      current_result = @request.result.is_a?(Hash) ? @request.result.deep_dup : {}
      if mark_cleanup_pending &&
          current_result["confirmation_handoff_pending"] != true &&
          current_result["confirmation_cleanup_pending"] != true &&
          current_result["execution_audit_pending"] != true
        outcome = :handoff_lost
        next
      end
      targets = @request.kind == "deletion" ? @request.external_cleanup_targets.order(:id).to_a : []
      promoted_external_steps = PrivacyExternalCleanupSettler.recompute_pending_external_steps(
        current_result: current_result,
        targets: targets
      )
      reconciled_manual = PrivacyExternalCleanupSettler.recompute_manual_steps(
        current_result: current_result.merge("manual_steps" => Array(current_result["manual_steps"]) | promoted_external_steps),
        targets: targets
      )
      current_result = current_result.except(
        "confirmation_handoff_pending",
        "confirmation_handoff_lease_expires_at",
        "pending_external_cleanup_steps"
      )
      current_result["manual_steps"] = (reconciled_manual | ["Confirmation email"]).uniq
      if mark_cleanup_pending
        live = inspect_live_confirmations
        merged_redacted = merged_redacted_confirmation_ids(
          current_result,
          [],
          live_anonymized_ids: live[:anonymized_ids],
          include_live_anonymized: true
        )
        live_pending = (live[:in_flight_ids] | live[:unredacted_ids]).uniq.sort
        if pending_delivery_id &&
            !live[:anonymized_ids].include?(pending_delivery_id.to_i) &&
            !live[:protected_ids].include?(pending_delivery_id.to_i)
          live_pending = (live_pending | [pending_delivery_id.to_i]).sort
        end
        current_result["confirmation_cleanup_pending"] = true
        current_result["execution_audit_pending"] = true
        current_result["order_count"] = order_count unless order_count.nil?
        if live_pending.any?
          current_result["pending_confirmation_redaction_delivery_ids"] = live_pending
        else
          current_result = current_result.except("pending_confirmation_redaction_delivery_ids")
        end
        if merged_redacted.any?
          current_result["redacted_confirmation_delivery_ids"] = merged_redacted
        else
          current_result = current_result.except("redacted_confirmation_delivery_ids")
        end
      end
      # Clearing the confirmation handoff ends the initial worker's ownership, so also invalidate
      # a stalled initial external cleanup lease. An operator's manual retry lease is left running.
      manual_step_attrs = { status: "partially_completed", result: current_result }
      if @request.initial_external_cleanup_lease?
        manual_step_attrs[:external_cleanup_lease_token] = nil
        manual_step_attrs[:external_cleanup_lease_expires_at] = nil
      end
      @request.update!(manual_step_attrs)
    end
    outcome
  end

  def finalize_synchronous_deletion!(actor:, request:, cleanup_failed:, redacted_ids: [], order_count:, cleanup: nil)
    observed_redacted_ids = redacted_ids.any? ? redacted_ids : Array(cleanup&.[](:redacted_ids))
    settle_deletion_confirmation!(
      actor: actor,
      request: request,
      order_count: order_count,
      cleanup_failed: cleanup_failed,
      newly_redacted_ids: observed_redacted_ids,
      schedule_retry: true,
      synchronous: true
    )
  rescue StandardError
    mark_confirmation_cleanup_pending!(
      schedule_retry: true,
      redacted_ids: observed_redacted_ids,
      audit_pending: true,
      order_count: order_count
    )
    raise
  end

  def scrub_locked_related_privacy_requests!(related_rows)
    related_rows.each do |item|
      if RetentionGuard.protected?(item)
        Rails.logger.info("[PrivacyRequest] skipped protected privacy_requests record")
        next
      end
      if active_deletion_lifecycle?(item)
        Rails.logger.info("[PrivacyRequest] preserved independently executing privacy_requests record")
        next
      end

      attrs = {
        requester_email: "deleted+request-#{item.id}@privacy.invalid",
        guest_challenge_digest: nil,
        guest_challenge_expires_at: nil,
        result: preserved_manual_work_result(item),
        verified_emails: [],
        updated_at: Time.current
      }
      if item.executed_at.nil?
        attrs[:verified_at] = nil
        attrs[:guest_challenge_passed_at] = nil
      end
      item.update_columns(attrs)
    end
  end

  def active_deletion_lifecycle?(item)
    return false unless item.kind == "deletion" && item.executed_at.present?
    return true if item.unresolved_external_cleanup? || item.external_cleanup_lease_active?

    item_result = item.result.is_a?(Hash) ? item.result : {}
    item_result["confirmation_handoff_pending"] == true ||
      item_result["confirmation_cleanup_pending"] == true ||
      item_result["execution_audit_pending"] == true ||
      Array(item_result["pending_confirmation_redaction_delivery_ids"]).any? ||
      Array(item_result["redacted_confirmation_delivery_ids"]).any? ||
      Array(item_result["pending_external_cleanup_steps"]).any?
  end

  def preserved_manual_work_result(item)
    return {} unless item.kind == "deletion" && item.executed_at.present?

    item_result = item.result.is_a?(Hash) ? item.result : {}
    manual_steps = Array(item_result["manual_steps"]).map(&:to_s).reject(&:blank?).uniq
    unreadable_ids = current_unreadable_recipient_delivery_ids(item_result)
    preserved = {}
    preserved["manual_steps"] = manual_steps if manual_steps.any?
    preserved["unreadable_recipient_delivery_ids"] = unreadable_ids if unreadable_ids.any?
    preserved
  end

  def current_unreadable_recipient_delivery_ids(result)
    return [] unless result.is_a?(Hash)

    Array(result["unreadable_recipient_delivery_ids"]).map(&:to_i).select(&:positive?).uniq.sort
  end

  def confirmation_cleanup_owner?(result)
    result["confirmation_cleanup_pending"] == true ||
      result["execution_audit_pending"] == true ||
      Array(result["pending_confirmation_redaction_delivery_ids"]).any? ||
      Array(result["redacted_confirmation_delivery_ids"]).any? ||
      Array(result["manual_steps"]).include?(CONFIRMATION_CLEANUP_MANUAL_STEP) ||
      Array(result["manual_steps"]).include?(PROTECTED_CONFIRMATION_MANUAL_STEP)
  end

  def merged_redacted_confirmation_ids(current_result, newly_redacted_ids, live_anonymized_ids: nil, include_live_anonymized: false)
    live_ids = if live_anonymized_ids.nil?
      MessageDelivery.where(privacy_request_id: @request.id)
        .select { |delivery| confirmation_already_anonymized?(delivery) }.map(&:id)
    else
      Array(live_anonymized_ids).map(&:to_i).select(&:positive?)
    end
    known_redacted = Array(current_result["redacted_confirmation_delivery_ids"]).map(&:to_i) & live_ids
    prior_pending_ids = Array(current_result["pending_confirmation_redaction_delivery_ids"]).map(&:to_i)
    already_anonymized_pending = prior_pending_ids & live_ids
    verified_newly_redacted = Array(newly_redacted_ids).map(&:to_i) & live_ids
    extra_live = include_live_anonymized ? live_ids : []
    (verified_newly_redacted | known_redacted | already_anonymized_pending | extra_live)
      .select(&:positive?).sort
  end

  def confirmation_delivery_retry_candidate?(delivery)
    delivery.template != PrivacyRequest::GUEST_CHALLENGE_TEMPLATE &&
      delivery.provider_id.blank? &&
      !delivery.content_replay_blocked? &&
      !delivery.provider_replay_expired? &&
      delivery.attempts < 5
  end

  def confirmation_awaiting_delivery?(delivery, now: Time.current, retry_info: nil)
    return false unless confirmation_delivery_retry_candidate?(delivery)

    if delivery.queued?
      true
    elsif delivery.failed?
      return false unless self.class.confirmation_retry_within_horizon?(delivery, now: now)

      info = retry_info || self.class.pending_delivery_retry_info(delivery, now: now)
      info[:pending]
    else
      false
    end
  end

  def confirmation_retry_wait_until(delivery, now: Time.current, retry_info: nil)
    return delivery.send_lease_expires_at if delivery.active_send_lease?(now)

    info = retry_info || self.class.pending_delivery_retry_info(delivery, now: now)
    scheduled_at = info[:scheduled_at]
    candidate = if scheduled_at && scheduled_at > now
      [scheduled_at, now + CONFIRMATION_CLEANUP_MIN_RETRY_BACKOFF].max
    elsif delivery.failed?
      backoff = [
        CONFIRMATION_CLEANUP_FAILED_BASE_BACKOFF * (2**[delivery.attempts, 0].max),
        CONFIRMATION_CLEANUP_FAILED_MAX_BACKOFF
      ].min
      now + backoff
    else
      now + CONFIRMATION_CLEANUP_MIN_RETRY_BACKOFF
    end
    if delivery.failed?
      horizon_deadline = self.class.confirmation_retry_horizon_deadline(delivery, now: now)
      candidate = [candidate, horizon_deadline].min if horizon_deadline > now
    end
    candidate
  end

  def receipts_for_delivery(delivery)
    DataRetention.receipts_for_delivery(delivery)
  end

  def enqueue_confirmation_cleanup_retry!(wait_until:, current_active_job_id: nil, current_provider_job_id: nil)
    RuntimeRecoveryJob.enqueue_privacy_confirmation_cleanup!(
      @request.id,
      wait_until: wait_until,
      require_no_pending_deliveries: false,
      current_active_job_id: current_active_job_id,
      current_provider_job_id: current_provider_job_id
    )
  rescue StandardError => enqueue_error
    Rails.logger.error("[PrivacyRequest] Failed to enqueue confirmation cleanup retry request=#{@request.id}: #{enqueue_error.class}")
  end

  def mark_confirmation_cleanup_pending!(schedule_retry:, redacted_ids: [], audit_pending: false, order_count: nil)
    updated = false
    with_locked_request_and_retention do
      next if RetentionGuard.protected?(@request)

      current_result = @request.result.is_a?(Hash) ? @request.result.deep_dup : {}
      unless confirmation_cleanup_owner?(current_result) || current_result["confirmation_handoff_pending"] == true
        next
      end

      live = inspect_live_confirmations
      # Merge prior pending and persisted anonymized evidence BEFORE replacing
      # or clearing pending_confirmation_redaction_delivery_ids.
      merged_redacted = merged_redacted_confirmation_ids(
        current_result,
        redacted_ids,
        live_anonymized_ids: live[:anonymized_ids],
        include_live_anonymized: audit_pending || current_result["execution_audit_pending"] == true
      )
      pending_ids = (live[:in_flight_ids] | live[:unredacted_ids]).uniq.sort
      manual_steps = Array(current_result["manual_steps"]) | [CONFIRMATION_CLEANUP_MANUAL_STEP]
      current_result["manual_steps"] = manual_steps
      if pending_ids.any?
        current_result["pending_confirmation_redaction_delivery_ids"] = pending_ids
      else
        current_result = current_result.except("pending_confirmation_redaction_delivery_ids")
      end
      if merged_redacted.any?
        current_result["redacted_confirmation_delivery_ids"] = merged_redacted
      else
        current_result = current_result.except("redacted_confirmation_delivery_ids")
      end
      current_result["confirmation_cleanup_pending"] = true
      if audit_pending
        current_result["execution_audit_pending"] = true
        current_result["order_count"] = order_count unless order_count.nil?
      end
      @request.update!(status: "partially_completed", result: current_result)
      updated = true
    end
    return unless schedule_retry && updated

    enqueue_confirmation_cleanup_retry!(wait_until: Time.current + 1.second)
  end

  def redact_settled_confirmation_deliveries!(redacted_ids_out: nil)
    confirmations = MessageDelivery.where(privacy_request_id: @request.id).order(:id)
    redacted_ids = redacted_ids_out || []

    confirmations.find_each do |confirmation|
      written_in_tx = false
      LegalHold.with_retention_lock do
        confirmation.with_lock do
          if RetentionGuard.protected?(confirmation)
            Rails.logger.info("[PrivacyRequest] skipped protected confirmation message_deliveries record")
            next
          end
          if confirmation.active_send_lease? || confirmation_awaiting_delivery?(confirmation)
            Rails.logger.info("[PrivacyRequest] deferred in-flight confirmation message_deliveries record")
            next
          end

          unless confirmation_already_anonymized?(confirmation)
            written_in_tx = DataRetention.anonymize_message_delivery!(
              confirmation,
              recipient: "deleted@privacy.invalid",
              stamp_retention: false
            )
          end

          # Lock order (docs/LOCKING.md): delivery -> receipts by ascending ID,
          # matching MessageProviderEventProcessor so concurrent settlement and
          # cleanup serialize cleanly without deadlock.
          receipts_for_delivery(confirmation).order(:id).find_each do |event|
            event.with_lock do
              next if RetentionGuard.protected?(event)

              DataRetention.anonymize_message_provider_event_locked!(event, stamp_retention: false)
            end
          end
        end
      end
      # Append only after both delivery and receipt writes commit.
      redacted_ids << confirmation.id if written_in_tx
    end

    redacted_ids
  end

  def inspect_live_confirmations
    now = Time.current
    in_flight_ids = []
    earliest_lease_expires_at = nil
    protected_ids = []
    unredacted_ids = []
    anonymized_ids = []

    MessageDelivery.where(privacy_request_id: @request.id).order(:id).each do |confirmation|
      if RetentionGuard.protected?(confirmation)
        protected_ids << confirmation.id
      elsif confirmation_already_anonymized?(confirmation)
        anonymized_ids << confirmation.id
      elsif confirmation.active_send_lease?(now)
        in_flight_ids << confirmation.id
        candidate_retry_at = confirmation_retry_wait_until(confirmation, now: now)
        earliest_lease_expires_at = [earliest_lease_expires_at, candidate_retry_at].compact.min
      else
        retry_info = if confirmation.failed? &&
            confirmation_delivery_retry_candidate?(confirmation) &&
            self.class.confirmation_retry_within_horizon?(confirmation, now: now)
          self.class.pending_delivery_retry_info(confirmation, now: now)
        end
        if confirmation_awaiting_delivery?(confirmation, now: now, retry_info: retry_info)
          in_flight_ids << confirmation.id
          candidate_retry_at = confirmation_retry_wait_until(confirmation, now: now, retry_info: retry_info)
          earliest_lease_expires_at = [earliest_lease_expires_at, candidate_retry_at].compact.min
        else
          unredacted_ids << confirmation.id
        end
      end
    end

    {
      in_flight_ids: in_flight_ids,
      earliest_lease_expires_at: earliest_lease_expires_at,
      protected_ids: protected_ids,
      unredacted_ids: unredacted_ids,
      anonymized_ids: anonymized_ids
    }
  end

  def audit_protected_executed_request!(actor:, request:, order_count:, newly_redacted_ids:, synchronous:)
    live = inspect_live_confirmations
    return { status: :protected, in_flight_ids: live[:in_flight_ids], protected_ids: live[:protected_ids], redacted_ids: [] } unless @request.executed_at.present?

    current_result = @request.result.is_a?(Hash) ? @request.result : {}
    audit_pending = current_result["execution_audit_pending"] == true
    handoff_pending = current_result["confirmation_handoff_pending"] == true
    unless audit_pending || handoff_pending || confirmation_cleanup_owner?(current_result)
      return { status: :protected, in_flight_ids: live[:in_flight_ids], protected_ids: live[:protected_ids], redacted_ids: [] }
    end

    existing_audits = AuditLog.where(action: "privacy_request.executed", auditable: @request).order(:id).to_a
    hold_reason = DataRetention.held?(@request) ? "legal_hold" : "protected_record"
    unreadable_ids = current_unreadable_recipient_delivery_ids(current_result)

    if audit_pending
      already_audited = existing_audits.any? do |entry|
        meta = entry.metadata.is_a?(Hash) ? entry.metadata : {}
        meta["phase"] == PROTECTED_EXECUTION_PHASE ||
          ((meta["phase"].blank? || meta["phase"] == CONFIRMATION_CLEANUP_PHASE) &&
            meta["protected_by_legal_hold"] == true)
      end
      all_redacted_ids = merged_redacted_confirmation_ids(
        current_result,
        newly_redacted_ids,
        live_anonymized_ids: live[:anonymized_ids],
        include_live_anonymized: true
      )
      unless already_audited
        manual_steps = (
          Array(current_result["manual_steps"]) |
          Array(current_result["pending_external_cleanup_steps"]) |
          Array(@post_erasure_external_manual_steps)
        ).map(&:to_s).reject(&:blank?).uniq
        manual_steps |= [PROTECTED_CONFIRMATION_MANUAL_STEP] if live[:protected_ids].any?
        exempted_waivers = current_result["retained_waiver_acceptances"].to_i
        resolved_order_count = order_count.nil? ? current_result["order_count"] : order_count
        audit_meta = build_protected_audit_metadata(
          phase: PROTECTED_EXECUTION_PHASE,
          hold_reason: hold_reason,
          order_count: resolved_order_count,
          exempted_waivers: exempted_waivers,
          manual_steps: manual_steps,
          pending_ids: (live[:in_flight_ids] | live[:unredacted_ids]).uniq.sort,
          redacted_ids: all_redacted_ids,
          protected_ids: live[:protected_ids],
          unreadable_recipient_delivery_ids: unreadable_ids
        )
        AuditLogger.record!(
          action: "privacy_request.executed",
          auditable: @request,
          actor: actor || @request.executed_by,
          metadata: audit_meta,
          request: request
        )
      end
    else
      cleanup_audited = existing_audits.any? do |entry|
        meta = entry.metadata.is_a?(Hash) ? entry.metadata : {}
        [PROTECTED_CLEANUP_PHASE, CONFIRMATION_CLEANUP_PHASE].include?(meta["phase"])
      end
      all_redacted_ids = merged_redacted_confirmation_ids(
        current_result,
        newly_redacted_ids,
        live_anonymized_ids: live[:anonymized_ids],
        include_live_anonymized: false
      )
      unless cleanup_audited
        manual_steps = Array(current_result["manual_steps"]).map(&:to_s).reject(&:blank?).uniq
        manual_steps |= [PROTECTED_CONFIRMATION_MANUAL_STEP] if live[:protected_ids].any?
        audit_meta = build_protected_audit_metadata(
          phase: PROTECTED_CLEANUP_PHASE,
          hold_reason: hold_reason,
          order_count: nil,
          exempted_waivers: 0,
          manual_steps: manual_steps,
          pending_ids: (live[:in_flight_ids] | live[:unredacted_ids]).uniq.sort,
          redacted_ids: all_redacted_ids,
          protected_ids: live[:protected_ids],
          unreadable_recipient_delivery_ids: unreadable_ids
        )
        AuditLogger.record!(
          action: "privacy_request.executed",
          auditable: @request,
          actor: actor || @request.executed_by,
          metadata: audit_meta,
          request: request
        )
      end
    end

    {
      status: :protected,
      in_flight_ids: live[:in_flight_ids],
      protected_ids: live[:protected_ids],
      redacted_ids: all_redacted_ids
    }
  end

  def build_protected_audit_metadata(phase:, hold_reason:, order_count:, exempted_waivers:,
    manual_steps:, pending_ids:, redacted_ids:, protected_ids:, unreadable_recipient_delivery_ids: [])
    audit_meta = {
      kind: @request.kind,
      status: "partially_completed",
      phase: phase,
      protected_by_legal_hold: true,
      hold_reason: hold_reason,
      redacted_delivery_ids: redacted_ids,
      protected_delivery_ids: protected_ids
    }
    audit_meta[:order_count] = order_count.to_i unless order_count.nil?
    if exempted_waivers.positive?
      audit_meta[:retained_waiver_acceptances] = exempted_waivers
      audit_meta[:exemptions] = ["signed_waiver_legal_claims"]
    end
    audit_meta[:manual_steps] = manual_steps if manual_steps.any?
    audit_meta[:pending_confirmation_redaction_delivery_ids] = pending_ids if pending_ids.any?
    if unreadable_recipient_delivery_ids.any?
      audit_meta[:unreadable_recipient_delivery_ids] = unreadable_recipient_delivery_ids
    end
    audit_meta
  end

  def settle_deletion_confirmation!(actor: nil, request: nil, order_count: nil, cleanup_failed: false,
    newly_redacted_ids: [], schedule_retry: true, synchronous: false,
    current_active_job_id: nil, current_provider_job_id: nil)
    2.times do |pass|
      outcome = nil
      retry_at = nil

      with_locked_settlement_requests do |related_rows|
        if RetentionGuard.protected?(@request)
          Rails.logger.info("[PrivacyRequest] skipped protected privacy_requests record")
          outcome = audit_protected_executed_request!(
            actor: actor,
            request: request,
            order_count: order_count,
            newly_redacted_ids: newly_redacted_ids,
            synchronous: synchronous
          )
          next
        end

        current_result = @request.result.is_a?(Hash) ? @request.result.deep_dup : {}
        if current_result["confirmation_handoff_pending"] == true
          outcome = { status: :deferred, in_flight_ids: [], protected_ids: [], redacted_ids: newly_redacted_ids }
          next
        end

        audit_pending = current_result["execution_audit_pending"] == true
        owned = synchronous ? audit_pending : confirmation_cleanup_owner?(current_result)
        unless owned
          outcome = { status: :already_settled, in_flight_ids: [], protected_ids: [], redacted_ids: newly_redacted_ids }
          next
        end

        live = inspect_live_confirmations
        if live[:unredacted_ids].any? && !cleanup_failed && pass.zero?
          outcome = :retry_scan
          next
        end

        all_redacted_ids = merged_redacted_confirmation_ids(
          current_result,
          newly_redacted_ids,
          live_anonymized_ids: live[:anonymized_ids],
          include_live_anonymized: audit_pending
        )
        pending_ids = (live[:in_flight_ids] | live[:unredacted_ids]).uniq.sort
        protected_ids = live[:protected_ids]
        settled_cleanup = !cleanup_failed && pending_ids.empty? && protected_ids.empty?
        scrubbed_email = "deleted+request-#{@request.id}@privacy.invalid"
        exempted_waivers = current_result["retained_waiver_acceptances"].to_i
        resolved_order_count = order_count.nil? ? current_result["order_count"] : order_count
        unreadable_ids = current_unreadable_recipient_delivery_ids(current_result)
        external_targets = @request.external_cleanup_targets.order(:id).to_a
        has_unresolved_external = external_targets.any?(&:unresolved?)
        reconciled_external_manual = PrivacyExternalCleanupSettler.recompute_manual_steps(
          current_result: current_result,
          targets: external_targets
        )

        if settled_cleanup
          scrub_locked_related_privacy_requests!(related_rows)
          remaining_manual = reconciled_external_manual -
            [CONFIRMATION_CLEANUP_MANUAL_STEP, PROTECTED_CONFIRMATION_MANUAL_STEP]
          final_status = (has_unresolved_external || remaining_manual.any? || unreadable_ids.any?) ?
            "partially_completed" : "completed"
          settled_result = {}
          settled_result["manual_steps"] = remaining_manual if remaining_manual.any?
          settled_result["unreadable_recipient_delivery_ids"] = unreadable_ids if unreadable_ids.any?
          attrs = {
            status: final_status,
            result: settled_result
          }
          if has_unresolved_external && @request.external_cleanup_review_at.nil?
            attrs[:external_cleanup_review_at] = Time.current + PrivacyRequest::EXTERNAL_CLEANUP_REVIEW_WINDOW
          end
          if @request.requester_email != scrubbed_email
            attrs.merge!(
              requester_email: scrubbed_email,
              guest_challenge_digest: nil,
              guest_challenge_expires_at: nil,
              verified_emails: []
            )
          end
          @request.update!(attrs)

          audit_meta = build_execution_audit_metadata(
            synchronous: synchronous,
            audit_pending: audit_pending,
            final_status: final_status,
            order_count: resolved_order_count,
            exempted_waivers: exempted_waivers,
            manual_steps: remaining_manual,
            pending_ids: [],
            redacted_ids: all_redacted_ids,
            protected_ids: protected_ids,
            unreadable_recipient_delivery_ids: unreadable_ids
          )
          AuditLogger.record!(
            action: "privacy_request.executed",
            auditable: @request,
            actor: actor || (audit_pending ? @request.executed_by : nil),
            metadata: audit_meta,
            request: request
          )
          outcome = {
            status: :completed,
            in_flight_ids: [],
            protected_ids: protected_ids,
            redacted_ids: all_redacted_ids
          }
        elsif pending_ids.any? || cleanup_failed
          manual_steps = reconciled_external_manual | [CONFIRMATION_CLEANUP_MANUAL_STEP]
          manual_steps |= [PROTECTED_CONFIRMATION_MANUAL_STEP] if protected_ids.any?
          manual_steps -= [PROTECTED_CONFIRMATION_MANUAL_STEP] if protected_ids.empty?
          # Never restore stale IDs from current_result when live pending_ids is
          # empty (e.g., another worker committed redaction after a receipt error);
          # confirmation_cleanup_pending + manual_steps retain error-only durability.
          final_pending_ids = pending_ids

          if synchronous
            scrub_locked_related_privacy_requests!(related_rows)
            scrubbed_result = {
              "manual_steps" => manual_steps,
              "confirmation_cleanup_pending" => true
            }
            scrubbed_result["pending_confirmation_redaction_delivery_ids"] = final_pending_ids if final_pending_ids.any?
            scrubbed_result["unreadable_recipient_delivery_ids"] = unreadable_ids if unreadable_ids.any?
            sync_attrs = {
              status: "partially_completed",
              requester_email: scrubbed_email,
              guest_challenge_digest: nil,
              guest_challenge_expires_at: nil,
              result: scrubbed_result,
              verified_emails: []
            }
            if has_unresolved_external && @request.external_cleanup_review_at.nil?
              sync_attrs[:external_cleanup_review_at] = Time.current + PrivacyRequest::EXTERNAL_CLEANUP_REVIEW_WINDOW
            end
            @request.update!(sync_attrs)
            audit_meta = build_execution_audit_metadata(
              synchronous: true,
              audit_pending: audit_pending,
              final_status: "partially_completed",
              order_count: resolved_order_count,
              exempted_waivers: exempted_waivers,
              manual_steps: manual_steps,
              pending_ids: final_pending_ids,
              redacted_ids: all_redacted_ids,
              protected_ids: protected_ids,
              unreadable_recipient_delivery_ids: unreadable_ids
            )
            AuditLogger.record!(
              action: "privacy_request.executed",
              auditable: @request,
              actor: actor,
              metadata: audit_meta,
              request: request
            )
          else
            updated_result = current_result.merge(
              "manual_steps" => manual_steps,
              "confirmation_cleanup_pending" => true
            )
            if final_pending_ids.any?
              updated_result["pending_confirmation_redaction_delivery_ids"] = final_pending_ids
            else
              updated_result = updated_result.except("pending_confirmation_redaction_delivery_ids")
            end
            if all_redacted_ids.any?
              updated_result["redacted_confirmation_delivery_ids"] = all_redacted_ids
            else
              updated_result = updated_result.except("redacted_confirmation_delivery_ids")
            end
            @request.update!(status: "partially_completed", result: updated_result)
          end

          retry_at = if live[:earliest_lease_expires_at]
            [live[:earliest_lease_expires_at] + 1.second, Time.current + 1.second].max
          else
            Time.current + 1.second
          end
          outcome = {
            status: :deferred,
            in_flight_ids: live[:in_flight_ids],
            protected_ids: protected_ids,
            redacted_ids: all_redacted_ids
          }
        else
          # Only legally protected confirmation deliveries remain; no in-flight work.
          remaining_manual = (reconciled_external_manual - [CONFIRMATION_CLEANUP_MANUAL_STEP]) |
            [PROTECTED_CONFIRMATION_MANUAL_STEP]
          settled_result = { "manual_steps" => remaining_manual }
          settled_result["unreadable_recipient_delivery_ids"] = unreadable_ids if unreadable_ids.any?
          if synchronous || audit_pending
            scrub_locked_related_privacy_requests!(related_rows)
            attrs = { status: "partially_completed", result: settled_result }
            if @request.requester_email != scrubbed_email
              attrs.merge!(
                requester_email: scrubbed_email,
                guest_challenge_digest: nil,
                guest_challenge_expires_at: nil,
                verified_emails: []
              )
            end
            @request.update!(attrs)
            audit_meta = build_execution_audit_metadata(
              synchronous: synchronous,
              audit_pending: audit_pending,
              final_status: "partially_completed",
              order_count: resolved_order_count,
              exempted_waivers: exempted_waivers,
              manual_steps: remaining_manual,
              pending_ids: [],
              redacted_ids: all_redacted_ids,
              protected_ids: protected_ids,
              unreadable_recipient_delivery_ids: unreadable_ids
            )
            AuditLogger.record!(
              action: "privacy_request.executed",
              auditable: @request,
              actor: actor || @request.executed_by,
              metadata: audit_meta,
              request: request
            )
          else
            scrub_locked_related_privacy_requests!(related_rows)
            @request.update!(status: "partially_completed", result: settled_result)
          end
          outcome = {
            status: :completed,
            in_flight_ids: [],
            protected_ids: protected_ids,
            redacted_ids: all_redacted_ids
          }
        end
      end

      if outcome == :retry_scan
        redact_settled_confirmation_deliveries!(redacted_ids_out: newly_redacted_ids)
        next
      end

      if retry_at && schedule_retry
        enqueue_confirmation_cleanup_retry!(
          wait_until: retry_at,
          current_active_job_id: current_active_job_id,
          current_provider_job_id: current_provider_job_id
        )
      end
      return outcome
    end
  end

  def build_execution_audit_metadata(synchronous:, audit_pending:, final_status:, order_count:,
    exempted_waivers:, manual_steps:, pending_ids:, redacted_ids:, protected_ids:,
    unreadable_recipient_delivery_ids: [])
    audit_meta = { kind: @request.kind, status: final_status }
    if synchronous
      audit_meta[:order_count] = order_count.to_i
      if exempted_waivers.positive?
        audit_meta[:retained_waiver_acceptances] = exempted_waivers
        audit_meta[:exemptions] = ["signed_waiver_legal_claims"]
      end
      audit_meta[:manual_steps] = manual_steps if manual_steps.any?
      audit_meta[:pending_confirmation_redaction_delivery_ids] = pending_ids if pending_ids.any?
      audit_meta[:redacted_delivery_ids] = redacted_ids if redacted_ids.any?
      audit_meta[:protected_delivery_ids] = protected_ids if protected_ids.any?
    else
      audit_meta[:phase] = CONFIRMATION_CLEANUP_PHASE
      audit_meta[:redacted_delivery_ids] = redacted_ids
      audit_meta[:protected_delivery_ids] = protected_ids
      audit_meta[:manual_steps] = manual_steps if manual_steps.any?
      if audit_pending
        audit_meta[:order_count] = order_count.to_i unless order_count.nil?
        if exempted_waivers.positive?
          audit_meta[:retained_waiver_acceptances] = exempted_waivers
          audit_meta[:exemptions] = ["signed_waiver_legal_claims"]
        end
      end
    end
    if unreadable_recipient_delivery_ids.any?
      audit_meta[:unreadable_recipient_delivery_ids] = unreadable_recipient_delivery_ids
    end
    audit_meta
  end

  def confirmation_already_anonymized?(delivery)
    delivery.recipient == "deleted@privacy.invalid" &&
      !delivery.prepared_request? &&
      delivery.last_error.nil? &&
      delivery.send_lease_token.nil? &&
      delivery.send_lease_expires_at.nil? &&
      delivery.metadata.to_h.except("provider_address_invalid", "bounce_classification").empty? &&
      delivery.content_replay_blocked? &&
      !(%w[queued delayed failed].include?(delivery.status) && delivery.provider_id.blank?)
  end

  def update_request_unless_protected!(validate_execution: false, **attributes)
    with_locked_request_and_retention do
      if validate_execution
        reset_derived_state!
        validate_locked_execution_eligibility!
      elsif RetentionGuard.protected?(@request)
        Rails.logger.info("[PrivacyRequest] skipped protected privacy_requests record")
        raise Blocked, "A protected request now blocks processing"
      end
      @request.update!(attributes)
    end
  end

  def export_fields(record, *columns)
    columns.to_h { |column| [column, record.public_send(column)] }
  end

  def execute_deletion!(actor)
    DataRetention.ensure_destructive_enabled!
    user = nil
    clerk_id = nil
    uploads = []
    pending_external_steps = []
    committed = false
    LegalHold.with_retention_lock do
      PrivacyRequest.transaction do
        @request.lock!
        DataRetention.ensure_destructive_enabled!
        reset_derived_state!
        validate_locked_execution_eligibility!
        user = @request.user
        clerk_id = user&.clerk_id
        # Lock every address affected by erasure, including saved follow identities
        # that no longer match the account's current contact address.
        consent_emails = buyer_emails + [user&.email]
        consent_emails += OrganizerFollow.where(user_id: user.id).pluck(:email_opted_in_address) if user
        EmailPreferences.with_platform_locks_for(consent_emails, create_preference: false) do
          follows = OrganizerFollow.where(email_opted_in_address: buyer_emails)
          follows = follows.or(OrganizerFollow.where(user_id: user.id)) if user
          follows.order(:id).lock.load
          # Lock each rank across the whole request before descending to the next.
          organization_ids = orders.map { |order| order.event.organization_id }.uniq
          Organization.where(id: organization_ids).order(:id).lock("FOR UPDATE").load
          Event.where(id: orders.map(&:event_id)).order(:id).lock("FOR UPDATE").load
          orders.each(&:lock!)
          Ticket.where(order_id: orders.map(&:id)).order(:id).lock("FOR UPDATE").load
          uploads = user ? ImageUploadReceipt.where(user_id: user.id).order(:id).lock("FOR UPDATE").to_a : []
          pending_external_steps = []
          pending_external_steps << PrivacyRequest::EXTERNAL_CLEANUP_S3_STEP if uploads.any?
          pending_external_steps << PrivacyRequest::EXTERNAL_CLEANUP_CLERK_STEP if clerk_id.present?
          raise Blocked, "A legal hold or money operation now blocks deletion" if blockers.any?
          raise Blocked, "A protected record now blocks deletion" if
            RetentionGuard.protected_batch?(orders).values.any?

          if clerk_id.present? || uploads.any?
            PrivacyExternalCleanupTarget.require_usable_encryption!
          end

          external_hold_scope = {
            "privacy_request_id" => @request.id,
            "user_id" => user&.id,
            "order_ids" => orders.map(&:id).uniq.sort,
            "event_ids" => orders.map(&:event_id).compact.uniq.sort,
            "organization_ids" => organization_ids.compact.uniq.sort,
            "buyer_emails" => (buyer_emails + [user&.email]).compact
              .map { |email| email.to_s.strip.downcase }.reject(&:blank?).uniq.sort
          }

          current_plan = plan
          owned_orders = current_plan.orders.select { |order| buyer_owned?(order) }
          owned_references = owned_orders.map(&:reference)
          personal_values = personal_tokens + owned_orders.flat_map { |order| [order.buyer_name, order.refund_reason] }
            .compact.reject { |value| value.length < 3 }
          buyer_emails.each { |email| PrivacyEmailSuppression.suppress!(email) }
          EmailPreference.where(email: buyer_emails).find_each do |preference|
            DataRetention.update_unheld(EmailPreference.where(id: preference.id), email: "deleted+preference-#{preference.id}@privacy.invalid", all_unsubscribed: true)
          end
          PlatformSubscriber.where(email: buyer_emails).find_each do |subscriber|
            DataRetention.update_unheld(PlatformSubscriber.where(id: subscriber.id), email: "deleted+subscriber-#{subscriber.id}@privacy.invalid", name: nil, interests: [], villages: [], status: "unsubscribed", confirmation_nonce: SecureRandom.hex(24))
          end
          EmailConsent.where(email: buyer_emails).find_each do |consent|
            DataRetention.update_unheld(EmailConsent.where(id: consent.id), email: "deleted+consent-#{consent.id}@privacy.invalid", ip: nil, user_agent: nil)
          end
          AudienceMailing.where("recipient_emails ?| array[:emails]", emails: buyer_emails).find_each do |mailing|
            DataRetention.update_unheld(AudienceMailing.where(id: mailing.id), recipient_emails: mailing.recipient_emails - buyer_emails)
          end
          DataRetention.update_unheld(OrganizerFollow.where(email_opted_in_address: buyer_emails),
            email_opted_in_address: nil, email_opted_in_at: nil, updated_at: Time.current)
          current_plan.orders.each do |order|
            written = DataRetention.anonymize_order!(order, buyer_owned: buyer_owned?(order),
              eligible_ticket_ids: order.tickets.where(id: current_plan.ticket_ids).pluck(:id),
              eligible_support_note_ids: current_plan.order_note_ids.fetch(order.id),
              anonymize_responses: current_plan.response_order_ids.include?(order.id),
              response_ticket_ids: order.tickets.where(id: current_plan.response_ticket_ids).pluck(:id),
              privacy_user_id: user&.id, privacy_emails: buyer_emails, privacy_names: personal_tokens)
            raise Blocked, "A protected order now blocks deletion" unless written
          end
          WalletPass.where(id: current_plan.wallet_pass_ids).find_each do |pass|
            pass.with_lock do
              if RetentionGuard.protected?(pass)
                Rails.logger.info("[PrivacyRequest] skipped protected wallet_passes record")
              else
                pass.destroy!
              end
            end
          end
          unreadable_recipient_delivery_ids = redact_references!(current_plan, user, owned_references, personal_values)
          uploads.each do |upload|
            PrivacyExternalCleanupTarget.create_s3_target!(
              privacy_request: @request,
              upload: upload,
              hold_scope: external_hold_scope
            )
          end
          if clerk_id.present?
            PrivacyExternalCleanupTarget.create_clerk_target!(
              privacy_request: @request,
              clerk_id: clerk_id,
              user_id: user.id,
              hold_scope: external_hold_scope
            )
          end
          if user
            [EventFavorite, OrganizerFollow, EventReminder].each do |model|
              model.where(user_id: user.id).find_each do |record|
                record.with_lock do
                  if RetentionGuard.protected?(record)
                    Rails.logger.info("[PrivacyRequest] skipped protected #{model.table_name} record")
                  else
                    record.delete
                  end
                end
              end
            end
            DataRetention.update_unheld(OrganizationMembership.where(user_id: user.id), user_id: nil,
              invited_email: "deleted+user-#{user.id}@privacy.invalid", updated_at: Time.current)
            DataRetention.update_unheld(OrganizerProfile.where(user_id: user.id), user_id: nil, verification_notes: nil,
              updated_at: Time.current)
            user.with_lock do
              raise Blocked, "A protected account now blocks deletion" if RetentionGuard.protected?(user)

              user.update_columns(clerk_id: "deleted-user-#{user.id}", email: nil, first_name: nil,
                last_name: nil, phone: nil, updated_at: Time.current)
            end
          end
          retained_waiver_count = WaiverAcceptance.where(
            order_id: owned_orders.map(&:id),
            ticket_id: [nil, *current_plan.ticket_ids],
            retention_anonymized_at: nil
          ).count
          now = Time.current
          commit_result = {
            "retained_financial_orders" => orders.count,
            "removed_saved_records" => true,
            "retained_waiver_acceptances" => retained_waiver_count,
            "exemptions" => retained_waiver_count.positive? ? ["signed_waiver_legal_claims"] : [],
            "order_count" => orders.count,
            "confirmation_handoff_pending" => true,
            "confirmation_handoff_lease_expires_at" => (now + CONFIRMATION_HANDOFF_LEASE).iso8601,
            "execution_audit_pending" => true
          }
          commit_result["pending_external_cleanup_steps"] = pending_external_steps if pending_external_steps.any?
          if unreadable_recipient_delivery_ids.any?
            commit_result["manual_steps"] = [UNREADABLE_RECIPIENT_DELIVERY_MANUAL_STEP]
            commit_result["unreadable_recipient_delivery_ids"] = unreadable_recipient_delivery_ids
          end
          commit_attrs = {
            status: "partially_completed",
            executed_by: actor,
            executed_at: now,
            result: commit_result
          }
          # The case is unresolved as soon as its cleanup targets commit, so it gets its review date here.
          if uploads.any? || clerk_id.present?
            commit_attrs[:external_cleanup_review_at] = now + PrivacyRequest::EXTERNAL_CLEANUP_REVIEW_WINDOW
          end
          update_request_unless_protected!(**commit_attrs)
        end
      end
    end
    committed = true

    begin
      settlement = PrivacyExternalCleanupSettler.settle_initial!(privacy_request: @request, actor: actor)
      if settlement[:post_commit_state] == :protected
        @post_erasure_external_manual_steps = Array(settlement[:manual_steps]).uniq
      end
      settlement[:post_commit_state]
    rescue Blocked
      raise
    rescue StandardError
      remaining_steps = remaining_external_cleanup_steps_fallback(pending_external_steps)
      release_confirmation_handoff_lease!(
        manual: [],
        remaining_external_steps: remaining_steps
      ) if committed
      raise
    end
  rescue DataRetention::InFlightDelivery, PrivacyExternalCleanupTarget::EncryptionUnavailable => error
    raise Blocked, error.message
  end

  def remaining_external_cleanup_steps_fallback(default_steps)
    unresolved = @request.external_cleanup_targets.unresolved.to_a
    steps = []
    steps << PrivacyRequest::EXTERNAL_CLEANUP_PROTECTED_S3_STEP if unresolved.any? { |t| t.target_kind == "s3_upload" && t.status == "held" }
    steps << PrivacyRequest::EXTERNAL_CLEANUP_S3_STEP if unresolved.any? { |t| t.target_kind == "s3_upload" && t.status != "held" }
    steps << PrivacyRequest::EXTERNAL_CLEANUP_CLERK_STEP if unresolved.any? { |t| t.target_kind == "clerk_user" }
    steps
  rescue StandardError
    default_steps
  end

  def redact_references!(current_plan, _user, owned_references, personal_values)
    note_ids = current_plan.event_note_ids | current_plan.order_note_ids.values.flatten
    SupportNote.where(id: note_ids).find_each do |note|
      note.with_lock do
        if RetentionGuard.protected?(note)
          Rails.logger.info("[PrivacyRequest] skipped protected support_notes record")
          next
        end
        next unless (@request.user_id && note.author_user_id == @request.user_id) ||
          contains_personal_token?(note.body, personal_values)

        SupportNote.where(id: note.id).update_all(body: "[redacted]",
          retention_anonymized_at: Time.current, updated_at: Time.current)
      end
    end
    AuditLog.where(id: current_plan.audit_ids).find_each do |audit|
      audit.with_lock do
        if RetentionGuard.protected?(audit)
          Rails.logger.info("[PrivacyRequest] skipped protected audit_logs record")
          next
        end
        own_request = audit.auditable_type == "PrivacyRequest" &&
          related_privacy_requests.where(id: audit.auditable_id).exists?
        own_execution_audit = own_request && audit.action == "privacy_request.executed"
        own_refund = audit.auditable_type == "Refund" &&
          Refund.where(id: audit.auditable_id, order_id: current_plan.orders.map(&:id),
            requested_by_id: [nil, @request.user_id]).exists?
        attrs = if own_execution_audit
          { before_data: {}, after_data: {}, metadata: safe_execution_audit_metadata(audit.metadata) }
        elsif own_request || own_refund
          { before_data: {}, after_data: {}, metadata: {} }
        else
          { before_data: redact_personal_value(audit.before_data, owned_references, personal_values),
            after_data: redact_personal_value(audit.after_data, owned_references, personal_values),
            metadata: redact_personal_value(audit.metadata, owned_references, personal_values) }
        end
        attrs[:ip_address] = nil if own_execution_audit || audit.actor_user_id == @request.user_id ||
          (audit.actor_user_id.nil? && own_request)
        attrs[:updated_at] = Time.current
        AuditLog.redact!(AuditLog.where(id: audit.id), attrs)
      end
    end
    MessageDelivery.where(id: current_plan.metadata_delivery_ids).order(:id).find_each do |delivery|
      delivery.with_lock do
        if RetentionGuard.protected?(delivery)
          Rails.logger.info("[PrivacyRequest] skipped protected message_deliveries record")
          next
        end
        if delivery.active_send_lease?
          raise Blocked, "An email delivery is currently in flight; retry after it settles"
        end
        tokens = personal_values + Array(delivery.metadata["items"]).filter_map do |item|
          item["reason"] if item.is_a?(Hash) && owned_references.include?(item["order_reference"])
        end
        redact_metadata_delivery!(delivery, owned_references, tokens)
        receipts_for_delivery(delivery).order(:id).find_each do |event|
          event.with_lock do
            next if RetentionGuard.protected?(event)

            MessageProviderEvent.where(id: event.id).update_all(
              payload: redact_personal_value(event.payload, owned_references, tokens),
              processing_error: redact_personal_value(event.processing_error, owned_references, tokens),
              updated_at: Time.current)
          end
        end
      end
    end
    unreadable_recipient_delivery_ids = []
    MessageDelivery.where(id: current_plan.recipient_delivery_ids).order(:id).find_each do |delivery|
      written = false
      LegalHold.with_retention_lock do
        delivery.with_lock do
          written = DataRetention.anonymize_message_delivery!(
            delivery,
            recipient: "deleted@privacy.invalid",
            stamp_retention: false,
            raise_on_in_flight: true
          )
          if written
            DataRetention.anonymize_delivery_receipts_locked!(delivery, stamp_retention: false)
          end
        end
      end
      if !written && unreadable_encrypted_delivery?(delivery)
        unreadable_recipient_delivery_ids << delivery.id
      end
    end
    unreadable_recipient_delivery_ids.sort
  end

  def unreadable_encrypted_delivery?(delivery)
    delivery.effective_outbound_payload
    delivery.effective_outbound_wire_body
    false
  rescue MessageWirePayload::Unavailable, ActiveRecord::Encryption::Errors::Base
    true
  end

  def safe_execution_audit_metadata(metadata)
    return {} unless metadata.is_a?(Hash)

    preserved = {}
    metadata.each do |raw_key, value|
      key = raw_key.to_s
      next unless SAFE_EXECUTION_AUDIT_METADATA_KEYS.include?(key)

      case key
      when "kind"
        preserved[key] = value if PrivacyRequest::KINDS.include?(value)
      when "status"
        preserved[key] = value if PrivacyRequest::STATUSES.include?(value)
      when "phase"
        preserved[key] = value if SAFE_EXECUTION_AUDIT_PHASES.include?(value)
      when "protected_by_legal_hold"
        preserved[key] = value if value == true || value == false
      when "hold_reason"
        preserved[key] = value if SAFE_EXECUTION_HOLD_REASONS.include?(value)
      when "order_count", "retained_waiver_acceptances"
        preserved[key] = value if value.is_a?(Integer) && value >= 0
      when "exemptions"
        safe_items = Array(value).select { |item| SAFE_EXECUTION_EXEMPTIONS.include?(item) }.uniq
        preserved[key] = safe_items if safe_items.any?
      when "manual_steps"
        safe_items = Array(value).select { |item| SAFE_EXECUTION_MANUAL_STEPS.include?(item) }.uniq
        preserved[key] = safe_items if safe_items.any?
      when "pending_confirmation_redaction_delivery_ids", "redacted_delivery_ids",
           "protected_delivery_ids", "unreadable_recipient_delivery_ids"
        if value.is_a?(Array)
          preserved[key] = value.select { |id| id.is_a?(Integer) && id.positive? }.uniq.sort
        end
      end
    end
    preserved
  end

  def redact_metadata_delivery!(delivery, owned_references, tokens)
    redacted_metadata = redact_personal_value(delivery.metadata, owned_references, tokens)
    if delivery.bounced? && redacted_metadata.is_a?(Hash) && redacted_metadata["bounce_classification"].blank?
      redacted_metadata = redacted_metadata.merge(
        "bounce_classification" => WaitlistDelivery.transient_bounce?(delivery) ? "transient" : "definitive"
      )
    end
    original_payload = delivery.effective_outbound_payload
    original_wire = delivery.effective_outbound_wire_body
    redacted_payload = original_payload.present? ? redact_personal_value(original_payload, owned_references, tokens) : {}
    payload_changed = redacted_payload != original_payload
    raw_wire_redacted = original_wire.present? ? redact_personal_value(original_wire, owned_references, tokens) : nil
    wire_changed = original_wire.present? && (payload_changed || raw_wire_redacted != original_wire)

    if payload_changed || wire_changed
      now = Time.current
      redacted_wire = if original_wire.present? && redacted_payload.present?
        JSON.generate(redacted_payload)
      end
      redacted_digest = redacted_wire && Digest::SHA256.hexdigest(redacted_wire)
      use_encrypted = delivery.encrypted_content? ||
        (MessageDelivery.encrypted_writes_enabled? && MessageDelivery.encryption_usable?)
      content_attrs = delivery.prepared_content_attributes(
        payload: redacted_payload,
        wire_body: redacted_wire,
        wire_body_digest: redacted_digest,
        encrypted: use_encrypted
      )
      attrs = content_attrs.merge(
        metadata: redacted_metadata,
        content_replay_blocked_at: delivery.content_replay_blocked_at || now,
        content_replay_block_reason: delivery.content_replay_block_reason || "privacy_redacted",
        send_lease_token: nil,
        send_lease_expires_at: nil
      )
      # Cancel non-terminal pre-provider deliveries so an older worker that
      # predates content_replay_blocked_at still treats the row as terminal
      # without resending redacted bytes under the original idempotency key,
      # while preserving provider_outcome_unknown for reconciliation.
      if %w[queued delayed failed].include?(delivery.status) && delivery.provider_id.blank?
        attrs[:status] = :cancelled
      end
      if delivery.payload_digest.present?
        attrs[:payload_digest] = redacted_payload.present? ?
          MessageWirePayload.payload_digest_for(redacted_payload) : nil
      end
      delivery.with_content_redaction_bypass(reason: "privacy_redacted") do
        delivery.update_with_finalization!(attrs, now: now)
      end
    elsif redacted_metadata != delivery.metadata
      delivery.update!(metadata: redacted_metadata)
    end
  end

  def personal_tokens
    names = [@request.user&.first_name, @request.user&.last_name]
    [*buyer_emails, *buyer_emails.map { |email| email.split("@").first }, *names, names.compact.join(" ")].compact
      .map(&:strip).reject(&:blank?).uniq
  end

  def token_pattern(token)
    escaped = Regexp.escape(token)
    token.length < 3 ? /(?<![[:alnum:]])#{escaped}(?![[:alnum:]])/i : /#{escaped}/i
  end

  def contains_personal_token?(text, tokens)
    tokens.any? { |token| text.to_s.match?(token_pattern(token)) }
  end

  def redact_personal_value(value, owned_references, tokens)
    case value
    when Hash
      fields = value.transform_keys(&:to_s)
      reference = fields["order_reference"]
      return value if reference.present? && !owned_references.include?(reference)

      emails = %w[email buyer_email attendee_email holder_email recipient_email].filter_map do |key|
        fields[key]&.to_s&.downcase
      end
      user_ids = %w[user_id buyer_user_id attendee_user_id holder_user_id].filter_map do |key|
        fields[key]&.to_s
      end
      phones = %w[phone buyer_phone attendee_phone].filter_map { |key| fields[key]&.to_s }
      names = %w[name first_name last_name buyer_name attendee_name].filter_map do |key|
        fields[key]&.to_s&.downcase
      end
      requester_names = tokens.filter_map { |token| token.to_s.downcase if token.present? }
      requester_phone = @request.user&.phone.to_s
      identified = emails.any? || user_ids.any? || phones.any? || names.any?
      owned_identity = if emails.any?
        emails.intersect?(buyer_emails)
      elsif user_ids.any?
        @request.user_id && user_ids.include?(@request.user_id.to_s)
      else
        (requester_phone.present? && phones.include?(requester_phone)) ||
          names.intersect?(requester_names)
      end
      owned_item = owned_references.include?(reference) || owned_identity
      return value if identified && !owned_item

      value.each_with_object({}) do |(key, item), result|
        next if owned_item && %w[buyer_email buyer_name reason refund_reason dispute_reason].include?(key.to_s)
        next if owned_item && %w[first_name last_name name email phone user_id attendee_name attendee_email
          attendee_phone buyer_phone holder_email holder_user_id].include?(key.to_s.downcase)
        next if item.is_a?(String) && tokens.any? { |token| item.casecmp?(token) }

        redacted = redact_personal_value(item, owned_references, tokens)
        next if owned_item && redacted.is_a?(Hash) && redacted.empty?

        result[key] = redacted
      end
    when Array then value.map { |item| redact_personal_value(item, owned_references, tokens) }
    when String
      tokens.reduce(value) { |text, token| text.gsub(token_pattern(token), "[redacted]") }
    else value
    end
  end
end

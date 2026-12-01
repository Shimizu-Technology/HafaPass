# frozen_string_literal: true

class RefundReconciliationActions
  class ActionError < StandardError; end
  class Forbidden < ActionError; end

  TYPES = { "refund" => Refund, "cancellation" => EventCancellationRefundItem,
    "request" => EventChangeResponse, "dispute" => Dispute, "exception" => ReconciliationException }.freeze

  def self.call(**options)
    new(**options).call
  end

  def initialize(type:, id:, action:, actor:, params: {}, request: nil, system: false, stripe_call_budget: nil, organization: nil)
    @type = type.to_s
    scope = TYPES.fetch(@type) { raise ActionError, "Refund item not found" }.all
    if organization
      scope = scope.joins(order: :event).where(events: { organization_id: organization.id })
    elsif !system && !actor&.admin?
      raise Forbidden, "Choose an organization to manage refunds"
    end
    @record = scope.find(id)
    @action = action.to_s
    @actor = actor
    @params = params.to_h.stringify_keys
    @request = request
    @system = system
    @stripe_call_budget = stripe_call_budget
  end

  def call
    authorize!
    audit!("refund_reconciliation.action_attempted", @record, { operation: @action })
    case @action
    when "retry" then retry_refund!
    when "resync" then resync_refund!
    when "manual_return" then record_manual_return!
    when "unable" then mark_unable!
    else raise ActionError, "Unknown refund action"
    end
  rescue StripeService::AmbiguousRefund => e
    raise if @system

    audit!("refund_reconciliation.unable", @record,
      { reason: "Provider refund lookup is ambiguous; manual finance review is required", error_class: e.class.name }) if @type == "refund"
    raise ActionError, e.message
  rescue Stripe::RateLimitError, StripeService::BudgetExceeded => e
    raise if @system

    raise ActionError, e.message
  rescue Commerce::RefundCreator::RefundError, StripeService::PaymentError, Stripe::StripeError => e
    raise ActionError, e.message
  end

  private

  def order
    @record.order
  end

  def event
    order.event
  end

  def authorize!
    return if @system && @action == "resync" && @type == "refund"

    raise Forbidden, "Sign in to manage refunds" unless @actor&.persisted?
    return if @actor.admin?

    unless %w[manual_return retry].include?(@action) && @type == "cancellation" &&
        OrganizationAuthorization.allowed?(user: @actor, organization: event.organization, permission: :refund, event: event)
      raise Forbidden, "You do not have permission to perform this action"
    end
  end

  def retry_refund!
    if @type == "request"
      return execute_buyer_request!
    end
    if @type == "exception"
      return refund_late_capture!
    end
    if @type == "cancellation"
      return retry_cancellation_item!
    end
    raise ActionError, "Only a failed or cancelled Stripe refund can be retried" unless
      @type == "refund" && (@record.failed? || @record.cancelled?) && @record.provider == "stripe"
    raise ActionError, "Historical provider observations are not refund requests to retry" if @record.historical_observation?
    if RefundReconciliationQueue.cancellation_item_refund?(@record)
      raise ActionError, "This refund belongs to an event cancellation refund. Retry it from the cancellation item."
    end
    raise ActionError, "Resolve the unknown provider result before retrying" if @record.failure_code == "provider_result_unknown"

    replacement = order.refunds.find_by(idempotency_key: "refund-reconciliation/#{@record.id}")
    return replacement if replacement
    return retry_repayment!(@record) if @record.payment && Commerce::BuyerRepayment.fenced_payment?(@record.payment)

    provider = find_provider_refund(@record)
    if provider && provider.status.to_s != "failed" && !%w[canceled cancelled].include?(provider.status.to_s)
      Commerce::RefundCreator.reconcile_refund!(refund: @record, provider_refund: provider)
      raise ActionError, "Stripe has not confirmed this refund failed; review its provider status"
    end
    raise ActionError, "Another refund is pending for this order" if order.refunds.pending.exists?
    amount = [@record.amount_cents, order.refundable_cents].min
    raise ActionError, "The buyer balance is already resolved" unless amount.positive?

    result = Commerce::RefundCreator.call(order: order, payment: @record.payment, amount_cents: amount,
      tickets: @record.tickets.to_a.presence,
      reason: @record.reason.presence || "refund_reconciliation_retry", requested_by: @actor,
      idempotency_key: "refund-reconciliation/#{@record.id}")
    audit!("refund_reconciliation.retry", @record, { retry_refund_id: result.id, amount_cents: amount })
    result
  end

  def retry_cancellation_item!
    item = @record
    raise ActionError, "Only a failed cancellation refund can be retried" unless item.failed?

    original = order.refunds.find_by(idempotency_key: item.refund_key)
    if original&.failure_code == "provider_result_unknown"
      raise ActionError, "Resolve the unknown Stripe result before retrying"
    end
    if original&.provider_refund_id.present?
      provider = find_provider_refund(original)
      unless provider && %w[failed canceled cancelled].include?(provider.status.to_s)
        raise ActionError, "Stripe has not confirmed the prior refund failed"
      end
    end
    raise ActionError, "Another refund is pending for this order" if order.refunds.pending.exists?

    item.with_lock do
      raise ActionError, "This cancellation item is no longer failed" unless item.failed?

      item.update!(status: :pending, retry_generation: item.retry_generation + (original ? 1 : 0), last_error: nil)
    end
    item.run.update!(status: :processing, completed_at: nil)
    EventCancellationRefundJob.perform_later(item.run_id)
    audit!("refund_reconciliation.cancellation_retry", item, { order_id: order.id })
    item
  end

  def refund_late_capture!
    unless Commerce::LateCaptureRefund.repayment_codes.include?(@record.code) && @record.open? && @record.payment
      raise ActionError, "Only an open late-capture exception can be refunded here"
    end

    retry_repayment!(@record)
  end

  # A fenced payment is returned only by the repayment workflow: a retry
  # continues its open operation, or reserves the next one for what is still
  # available once the earlier ones are verified (design §6.3).
  def retry_repayment!(record)
    result = Commerce::LateCaptureRefund.call(payment: record.payment, requested_by: @actor, source: "queue_retry")
    audit!("refund_reconciliation.retry", record, { retry_refund_id: result.id, amount_cents: result.amount_cents })
    result
  rescue Commerce::LateCaptureRefund::NotApplicable, Commerce::BuyerRepayment::Waiting => e
    raise ActionError, e.message
  end

  def execute_buyer_request!
    raise ActionError, "Only an unexecuted buyer request can be issued" unless @record.decision == "refund_requested"
    raise ActionError, "The buyer request already has a refund" if order.refunds.exists?(reason: "event_change_refund")

    # The buyer's window is judged when they asked, but only for an order that
    # predates a qualifying (net) change and only for tickets it still
    # controls. A request recorded in time is honoured after the event closes.
    requested_ids = @record.requested_ticket_ids.presence
    eligibility = EventChangeRefundEligibility.call(order: order, change: @record.event_change, at: @record.responded_at,
      recorded_request: true, ticket_ids: requested_ids)
    raise ActionError, eligibility.message unless eligibility.eligible?

    tickets = eligibility.tickets.select { |ticket| ticket.refundable_cents.positive? }
    raise ActionError, "The buyer balance is already resolved" if tickets.empty?

    result = Commerce::RefundCreator.call(order: order, tickets: tickets, reason: "event_change_refund",
      requested_by: @actor, idempotency_key: "event-change-reconciliation/#{@record.id}")
    audit!("refund_reconciliation.request_executed", @record, { refund_id: result.id })
    result
  end

  def resync_refund!
    if @type == "exception"
      unless Commerce::ExternalRefundRecovery::RECOVERABLE_CODES.include?(@record.code)
        raise ActionError, "This finance exception requires manual review"
      end
      result = Commerce::ExternalRefundRecovery.call(issue: @record, call_budget: @stripe_call_budget)
      audit!("refund_reconciliation.resynced", @record, { payment_id: @record.payment_id })
      return result
    end
    raise ActionError, "Only a pending Stripe refund can be checked" unless @type == "refund" && @record.pending? && @record.provider == "stripe"

    provider = find_provider_refund(@record)
    raise ActionError, "Stripe has no matching refund yet; keep this item open for review" unless provider
    if @record.provider_refund_id.present? && provider.id != @record.provider_refund_id
      raise ActionError, "Stripe returned a different refund; finance review is required"
    end
    # Found by this row's provider ID, or (for a fenced payment) by its own
    # key alone, so the identity is exact; an amount and date match is not.
    exact = @record.provider_refund_id.present? || Commerce::BuyerRepayment.fenced_payment?(@record.payment)
    result = Commerce::RefundCreator.reconcile_refund!(refund: @record, provider_refund: provider, identity_verified: exact)
    audit!("refund_reconciliation.resynced", @record, { provider_refund_id: provider.id, provider_status: provider.status })
    result
  end

  def find_provider_refund(refund)
    if refund.provider_refund_id.present?
      StripeService.retrieve_refund(refund.provider_refund_id, payment: refund.payment,
        call_budget: @stripe_call_budget)
    elsif Commerce::BuyerRepayment.fenced_payment?(refund.payment)
      # A fenced payment's pending refund is found only by its own key. A
      # Stripe refund without that key is someone else's movement and is
      # recorded on its own (Verify), never bound by amount and date.
      StripeService.find_refund(refund.payment.provider_payment_id,
        idempotency_key: refund.idempotency_key, payment: refund.payment, call_budget: @stripe_call_budget)
    else
      StripeService.find_refund(refund.payment.provider_payment_id,
        idempotency_key: refund.idempotency_key, payment: refund.payment,
        expected_amount_cents: refund.amount_cents, expected_created_at: refund.created_at,
        call_budget: @stripe_call_budget)
    end
  end

  def record_manual_return!
    raise ActionError, "Only a manual cancellation return can be recorded" unless @type == "cancellation" && @record.needs_manual?
    reference = @params["reference"].to_s.strip
    note = @params["note"].to_s.strip
    returned_at = @params["returned_at"].to_s
    raise ActionError, "Reference, return date, and note are required" if reference.blank? || returned_at.blank? || note.blank?
    raise ActionError, "Reference or note is too long" if reference.length > 255 || note.length > 2000

    item = @record
    result = nil
    # RefundCreator's prefix: organization (FOR NO KEY UPDATE) -> the order's
    # event in RefundCreator's mode -> order (docs/LOCKING.md).
    event.organization.with_lock("FOR NO KEY UPDATE") do
      order.event.lock!
      order.with_lock do
        item.with_lock do
          raise ActionError, "This return has already been resolved" unless item.needs_manual?
          payments = order.payments.where(status: [:succeeded, :partially_refunded]).excluding_isolated_captures
          payments = payments.merge(Payment.live_or_legacy_capture) if Rails.env.production?
          payment = payments.order(:id).first
          plan = EventCancellationRefunds.refund_plan(item)
          amount = plan[:amount_cents]
          raise ActionError, "The buyer balance is already resolved" unless amount.positive?

          kind = if order.payment_method == "door_cash" && payment&.provider == "door_cash"
            :cash_return
          elsif order.payment_method == "door_card" && payment && !%w[stripe door_cash].include?(payment.provider)
            :manual_card_return
          end
          raise ActionError, "This payment does not support manual return recording" unless kind
          raise Forbidden, "Only an administrator can record non-Stripe card returns" if kind == :manual_card_return && !@actor.admin?

          reason = if item.kind_pass_night?
            kind == :cash_return ? Passes::NightRefunds::CASH_REASON : Passes::NightRefunds::CARD_REASON
          else
            kind == :cash_return ? "event_cancelled_cash_return" : "event_cancelled_manual_card_return"
          end
          result = Commerce::RefundCreator.call(order: order, payment: payment, amount_cents: amount,
            reason: reason, requested_by: @actor, idempotency_key: item.refund_key, pass_night: plan[:pass_night],
            kind => { reference: reference, returned_at: returned_at })
          item.update!(status: :refunded, amount_cents: amount, last_error: nil) if result.succeeded?
          audit!("refund_reconciliation.manual_return", item,
            { order_id: order.id, refund_id: result.id, amount_cents: amount, reference: reference,
              note: note, method: kind == :cash_return ? "cash" : "card" })
        end
      end
    end
    item.run.reconcile_status!
    EventCancellationRefundJob.perform_later(item.run_id)
    result
  end

  def mark_unable!
    reason = @params["reason"].to_s.strip
    raise ActionError, "A reason is required" if reason.blank?
    raise ActionError, "Reason is too long" if reason.length > 2000
    unless RefundReconciliationQueue.new(event_id: event.id).entries.any? { |entry| entry[:type] == @type && entry[:id] == @record.id }
      raise ActionError, "This refund item is already resolved"
    end

    audit!("refund_reconciliation.unable", @record, { reason: reason })
    @record
  end

  def audit!(action, auditable, metadata)
    @audit_operation_id ||= @request&.request_id.presence || AuditContext.request_id.presence ||
      AuditContext.job_id.presence || SecureRandom.uuid
    outcome = case action
    when "refund_reconciliation.action_attempted", "refund_reconciliation.retry",
        "refund_reconciliation.cancellation_retry", "refund_reconciliation.request_executed" then "requested"
    when "refund_reconciliation.unable" then "unknown"
    when "refund_reconciliation.resynced"
      if (@type == "exception" && @record.resolved?) || (@type != "exception" && @record.succeeded?)
        "succeeded"
      elsif @type != "exception" && (@record.failed? || @record.cancelled?)
        "failed"
      else
        "requested"
      end
    else "succeeded"
    end
    AuditLogger.record!(action: action, auditable: auditable, actor: @actor,
      organization: event.organization, event: event, metadata: metadata, request: @request,
      source: @system ? "system" : (@actor&.admin? ? "admin" : "user"), outcome: outcome,
      deduplication_key: "refund_reconciliation:#{@type}:#{auditable.id}:#{@audit_operation_id}:#{@actor&.id}:#{action}:#{Digest::SHA256.hexdigest(JSON.generate(metadata.stringify_keys.sort.to_h))}")
  end
end

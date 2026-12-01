# frozen_string_literal: true

require "timeout"

class EventCancellationRefundJob < ApplicationJob
  class RunDeadlineExceeded < StandardError; end
  class ManualItemRefreshError < StandardError; end

  RUN_DEADLINE = 30.minutes
  queue_as :default
  limits_concurrency to: 1, key: ->(run_id) { run_id }, duration: RUN_DEADLINE + 5.minutes, group: self.name
  retry_on StandardError, wait: :polynomially_longer, attempts: 10

  def perform(run_id)
    Timeout.timeout(RUN_DEADLINE, RunDeadlineExceeded) { process_run(run_id) }
  end

  private

  def process_run(run_id)
    run = EventCancellationRefundRun.find(run_id)
    run.all_items.where(status: [:pending, :waiting_on_pending_refund, :waiting_on_dispute]).find_each do |item|
      # Match RefundCreator's organization -> order lock order. Read the
      # remaining amount under the order lock immediately before reserve.
      plan = lock_and_prepare(item, run)
      submit_refund(item, run, plan) if plan
    end
    # One stuck manual item must not stop the rest from refreshing; retry the
    # job for the failures after the run status reflects everything else.
    failures = []
    run.all_items.needs_manual.find_each do |item|
      run.event.organization.with_lock do
        item.order.with_lock do
          item.with_lock { EventCancellationRefunds.refresh_cash_item!(item, actor: AuditContext.actor || run.started_by) }
        end
      end
    rescue StandardError => e
      failures << "item #{item.id}: #{e.class}: #{e.message}"
    end
    run.reconcile_status!
    raise ManualItemRefreshError, failures.join("; ") if failures.any?
  end

  def prepare_item(item, run)
    return nil unless item.pending? || item.waiting_on_pending_refund? || item.waiting_on_dispute?

    order = item.order
    live_payment_ids = Payment.live_or_legacy_capture.where(order_id: order.id).select(:id)
    disputes = order.disputes.excluding_isolated_payments.excluding_repayment_fenced
    pending_refunds = order.refunds.pending.excluding_isolated_payments.excluding_repayment_fenced
    if Rails.env.production?
      disputes = disputes.where(payment_id: live_payment_ids)
      pending_refunds = pending_refunds.where(payment_id: live_payment_ids)
    end
    if disputes.open.exists?
      item.update!(status: :waiting_on_dispute, last_error: "Waiting for dispute resolution")
      return nil
    end
    existing = order.refunds.find_by(idempotency_key: item.refund_key)
    if existing&.failed? || existing&.cancelled?
      item.update!(status: :failed, last_error: existing.failure_message || "Provider refund failed")
      return nil
    end
    if existing&.pending? && existing.provider_refund_id.present?
      item.update!(status: :waiting_on_pending_refund, last_error: "Refund pending provider confirmation")
      return nil
    end
    if pending_refunds.where.not(id: existing&.id).exists?
      item.update!(status: :waiting_on_pending_refund, last_error: "Another refund is awaiting provider confirmation")
      return nil
    end

    plan = if existing&.pending?
      { amount_cents: existing.amount_cents, pass_night: existing.pass_night && { event_id: existing.pass_night["event_id"],
        shares: existing.pass_night_shares, final: !existing.preserves_tickets? } }
    else
      EventCancellationRefunds.refund_plan(item)
    end
    amount = plan[:amount_cents]
    if existing&.succeeded? && amount.positive?
      item.update!(retry_generation: item.retry_generation + 1)
      existing = nil
    end
    if existing&.succeeded? && amount.zero?
      item.update!(status: :refunded, amount_cents: existing.amount_cents, last_error: nil)
      return nil
    end
    if amount != item.amount_cents
      previous_amount = item.amount_cents
      item.update!(amount_cents: amount)
      AuditLogger.record!(action: "event.cancellation_refund_amount_changed", auditable: run.event,
        actor: AuditContext.actor || run.started_by, organization: run.event.organization,
        metadata: { order_id: order.id, previous_amount_cents: previous_amount, amount_cents: amount })
    end
    if amount.zero?
      message = if disputes.lost.exists?
        "Dispute lost; buyer refunded by chargeback"
      elsif item.kind_pass_night?
        Passes::NightRefunds::COVERED_MESSAGE
      else
        "Buyer balance already resolved"
      end
      item.update!(status: :skipped, last_error: message)
      return nil
    end

    eligible_payments = order.payments.where(status: [:succeeded, :partially_refunded])
      .excluding_isolated_captures.excluding_repayment_fenced
    eligible_payments = eligible_payments.merge(Payment.live_or_legacy_capture) if Rails.env.production?
    payment = eligible_payments.order(:id).first
    if order.payment_method == "door_cash" || payment&.provider == "door_cash"
      item.update!(status: :needs_manual, last_error: item.kind_pass_night? ?
        "Return this pass holder's share in cash, then record the return" : "Return cash to buyer, then record the return")
      return nil
    end
    unless payment&.provider == "stripe"
      item.update!(status: :needs_manual,
        last_error: "Return the card payment through its provider, then record the return with a reference")
      return nil
    end

    item.update!(status: :pending, last_error: nil)
    plan
  end

  def lock_and_prepare(item, run)
    run.event.organization.with_lock do
      item.order.with_lock do
        item.with_lock { prepare_item(item, run) }
      end
    end
  end

  def submit_refund(item, run, plan, replanned: false)
    error = nil
    waiting = nil
    changed = false
    begin
      payment = item.order.payments.where(status: [:succeeded, :partially_refunded])
        .excluding_isolated_captures.excluding_repayment_fenced
      payment = payment.merge(Payment.live_or_legacy_capture) if Rails.env.production?
      Commerce::RefundCreator.call(order: item.order, payment: payment.order(:id).first, amount_cents: plan[:amount_cents],
        reason: item.kind_pass_night? ? Passes::NightRefunds::REASON : "event_cancelled",
        requested_by: AuditContext.actor || run.started_by, idempotency_key: item.refund_key,
        pass_night: plan[:pass_night])
    rescue Commerce::RefundCreator::RefundWaiting => e
      # A dispute opened, or another refund was reserved, after planning.
      waiting = e.reason
    rescue Commerce::RefundCreator::PassShareChanged => e
      changed = true
      error = e.message
    rescue Commerce::RefundCreator::RefundError => e
      # A timeout remains reserved; retry_cancellation_refunds keeps its key.
      error = e.message
    end
    # The pass was refunded or its line used after planning; nothing was
    # reserved. Plan again once: a covered share closes as skipped.
    if changed && !replanned && item.order.refunds.find_by(idempotency_key: item.refund_key).nil?
      replan = lock_and_prepare(item, run)
      return submit_refund(item, run, replan, replanned: true) if replan

      return
    end
    item.with_lock do
      refund = item.order.refunds.find_by(idempotency_key: item.refund_key)
      if waiting && !refund&.succeeded?
        item.update!(status: waiting == :dispute ? :waiting_on_dispute : :waiting_on_pending_refund,
          last_error: waiting == :dispute ? "Waiting for dispute resolution" : "Waiting for an existing refund")
      elsif refund&.succeeded?
        item.update!(status: :refunded, amount_cents: refund.amount_cents, last_error: nil)
      elsif refund&.failed? || refund&.cancelled?
        item.update!(status: :failed, last_error: refund.failure_message || error || "Provider refund failed")
      elsif error == "Refund amount exceeds refundable balance" && refund.nil?
        item.update!(status: :failed, last_error: "Refund amount exceeds refundable balance; finance review is required")
      elsif error
        item.update!(status: :failed, last_error: error)
      else
        item.update!(status: :waiting_on_pending_refund, last_error: "Refund pending provider confirmation")
      end
    end
  end
end

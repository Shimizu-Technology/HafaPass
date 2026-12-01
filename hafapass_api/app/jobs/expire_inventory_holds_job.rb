# frozen_string_literal: true

class ExpireInventoryHoldsJob < ApplicationJob
  queue_as :default

  # Runs every minute. Expiring an order can call Stripe (check whether the
  # payment already succeeded, then cancel the PaymentIntent), so stop starting
  # new orders after this long and leave the rest for the next run. Holds stop
  # counting against inventory at expires_at whether or not this job has run
  # (InventoryHold.current), so a deferred order never blocks buyers.
  RUN_BUDGET = 45.seconds

  # Orders whose Stripe calls run at once. Each order costs two provider round
  # trips (about 250-300 ms each from Singapore), which capped a serial run at
  # about 65 orders a minute (docs/qa/hosted-rush-2026-11-30, finding 6).
  #
  # Only the network steps run in parallel. Every database transaction that
  # locks the event or the order still runs one at a time on the job's own
  # thread, in the same lock order as before, so the extra threads only run
  # short reads and single-row payment bookkeeping (the cancel follow-up
  # columns, an exception when a cancel fails), never a lock above the
  # payment. Stripe test mode allows about
  # 25 requests a second in total, so keep this low on test-mode load runs.
  DEFAULT_PROVIDER_CONCURRENCY = 4
  MAX_PROVIDER_CONCURRENCY = 16

  def self.provider_concurrency
    value = ENV.fetch("EXPIRY_PROVIDER_CONCURRENCY", DEFAULT_PROVIDER_CONCURRENCY.to_s)
    value.match?(/\A[1-9]\d*\z/) ? [value.to_i, MAX_PROVIDER_CONCURRENCY].min : DEFAULT_PROVIDER_CONCURRENCY
  end

  # Payments whose PaymentIntent cancel is retried per run
  # (Commerce::ProviderCancelFollowUp). Normally none: only a cancel that
  # failed, or never ran because a process stopped after its release.
  FOLLOW_UP_LIMIT = 100

  # The budget is checked before each batch. A batch already started is
  # bounded by its provider timeouts: lookups run in parallel and each stops
  # at OrderLifecycle::PROVIDER_CHECK_TIMEOUT (5 s), the releases are short
  # database transactions, and the cancels run in parallel and each stops at
  # EXPIRY_PROVIDER_CANCEL_TIMEOUT (10 s; a timed-out cancel is retried by
  # the follow-up). So a run ends within about budget + 15 s, and an
  # overlapping next run is safe (only a locked recheck that still sees the
  # order pending releases it; the follow-up claims each payment).
  def perform(now = Time.current, budget: RUN_BUDGET, concurrency: self.class.provider_concurrency)
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    over_budget = -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) - started >= budget.to_f }
    due = Order.pending.where(expires_at: ..now)
    last_started_id = nil
    deferred = 0
    @lookups_deferred = 0
    due.find_in_batches(batch_size: concurrency) do |orders|
      if over_budget.call
        deferred = due.where("orders.id > ?", last_started_id || 0).count
        break
      end

      expire_batch(orders, now)
      last_started_id = orders.last.id
    end
    if deferred.positive?
      Rails.logger.warn({ event: "order_expiry_budget_exhausted", deferred_orders: deferred,
        budget_seconds: budget.to_f }.to_json)
    end
    if @lookups_deferred.positive?
      Rails.logger.warn({ event: "order_expiry_lookups_deferred", deferred_orders: @lookups_deferred }.to_json)
    end
    follow_up_cancels(now, concurrency, over_budget)
    WaitlistOffer.where(status: :offered, expires_at: ..now).find_each { |offer| offer.expire!(at: now) }
    TicketTransfer.pending.where(expires_at: ..now).find_each do |transfer|
      TicketTransfers::Manager.expire!(transfer, at: now)
    rescue StandardError => e
      Sentry.capture_exception(e)
      Rails.logger.error({ event: "ticket_transfer_expiry_failed", ticket_transfer_id: transfer.id, error_class: e.class.name }.to_json)
    end
  end

  private

  # OrderLifecycle.expire! for each order, with the provider check and the
  # provider cancel of the whole batch run in parallel. An order whose check
  # raised is skipped (it stays pending for the next run), exactly as when
  # expire! raises. A check Stripe could not answer (ProviderCheckUnavailable,
  # already logged per order) is counted, not reported to Sentry.
  def expire_batch(orders, now)
    checks = in_parallel(orders) { |order| Commerce::OrderLifecycle.expiry_provider_check(order, at: now) }
    cancellations = []
    orders.zip(checks).each do |order, (check, check_error)|
      if check_error.is_a?(Commerce::OrderLifecycle::ProviderCheckUnavailable)
        @lookups_deferred += 1
        next
      end
      raise check_error if check_error

      _expired, payments = Commerce::OrderLifecycle.expire_after_provider_check!(order, check, at: now)
      cancellations << [order, payments] if payments.any?
    rescue StandardError => e
      report_failure(order, e)
    end
    in_parallel(cancellations) do |order, payments|
      Commerce::OrderLifecycle.cancel_expired_provider_payments!(order, payments)
    end.each_with_index do |(_, error), index|
      report_failure(cancellations[index].first, error) if error
    end
  end

  # Retries cancels that failed or never ran, in the same three steps: claim
  # and look up in parallel, settle on this thread (a succeeded payment is
  # completed under the usual locks, then refunded), cancel in parallel.
  def follow_up_cancels(now, concurrency, over_budget)
    Commerce::ProviderCancelFollowUp.due(at: now).limit(FOLLOW_UP_LIMIT).to_a.each_slice(concurrency) do |payments|
      break if over_budget.call

      checks = in_parallel(payments) { |payment| Commerce::ProviderCancelFollowUp.check(payment, at: now) }
      to_cancel = []
      payments.zip(checks).each do |payment, (check, error)|
        raise error if error
        next unless check

        to_cancel << check if Commerce::ProviderCancelFollowUp.settle!(check)
      rescue StandardError => e
        report_follow_up_failure(payment, e)
      end
      in_parallel(to_cancel) { |check| Commerce::ProviderCancelFollowUp.cancel!(check) }
        .each_with_index { |(_, error), index| report_follow_up_failure(to_cancel[index].payment, error) if error }
    end
  end

  # Returns [value, error] per item, in order. One item runs inline. Worker
  # threads carry the job's Sentry scope (job tags) and AuditContext, which
  # are per thread; the executor resets AuditContext, so it is set inside.
  def in_parallel(items)
    return items.map { |item| capture { yield(item) } } if items.size <= 1

    sentry_scope = Sentry.get_current_scope&.dup
    audit_context = AuditContext.attributes
    threads = items.map do |item|
      Thread.new do
        capture do
          Sentry.with_scope do |scope|
            scope&.update_from_scope(sentry_scope) if sentry_scope
            Rails.application.executor.wrap { AuditContext.set(audit_context) { yield(item) } }
          end
        end
      ensure
        ActiveRecord::Base.connection_pool.release_connection
      end
    end
    ActiveSupport::Dependencies.interlock.permit_concurrent_loads { threads.map(&:value) }
  end

  def capture
    [yield, nil]
  rescue StandardError => e
    [nil, e]
  end

  def report_follow_up_failure(payment, error)
    Sentry.capture_exception(error)
    Rails.logger.error({ event: "provider_cancel_follow_up_error", payment_id: payment.id, error_class: error.class.name }.to_json)
  end

  def report_failure(order, error)
    Sentry.capture_exception(error)
    Rails.logger.error({ event: "order_expiry_failed", order_id: order.id, error_class: error.class.name }.to_json)
  end
end

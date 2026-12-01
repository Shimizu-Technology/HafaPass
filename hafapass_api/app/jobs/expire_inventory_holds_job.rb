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
  # short unlocked reads (and an insert when a cancel fails) and never hold a
  # pooled connection while waiting on a lock. Stripe test mode allows about
  # 25 requests a second in total, so keep this low on test-mode load runs.
  DEFAULT_PROVIDER_CONCURRENCY = 4
  MAX_PROVIDER_CONCURRENCY = 16

  def self.provider_concurrency
    value = ENV.fetch("EXPIRY_PROVIDER_CONCURRENCY", DEFAULT_PROVIDER_CONCURRENCY.to_s)
    value.match?(/\A[1-9]\d*\z/) ? [value.to_i, MAX_PROVIDER_CONCURRENCY].min : DEFAULT_PROVIDER_CONCURRENCY
  end

  def perform(now = Time.current, budget: RUN_BUDGET, concurrency: self.class.provider_concurrency)
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    due = Order.pending.where(expires_at: ..now)
    last_started_id = nil
    deferred = 0
    due.find_in_batches(batch_size: concurrency) do |orders|
      if Process.clock_gettime(Process::CLOCK_MONOTONIC) - started >= budget.to_f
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
  # expire! raises.
  def expire_batch(orders, now)
    checks = in_parallel(orders) { |order| Commerce::OrderLifecycle.expiry_provider_check(order, at: now) }
    cancellations = []
    orders.zip(checks).each do |order, (check, check_error)|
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

  # Returns [value, error] per item, in order. One item runs inline.
  def in_parallel(items)
    return items.map { |item| capture { yield(item) } } if items.size <= 1

    threads = items.map do |item|
      Thread.new do
        Rails.application.executor.wrap { capture { yield(item) } }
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

  def report_failure(order, error)
    Sentry.capture_exception(error)
    Rails.logger.error({ event: "order_expiry_failed", order_id: order.id, error_class: error.class.name }.to_json)
  end
end

# frozen_string_literal: true

class ExpireInventoryHoldsJob < ApplicationJob
  include ParallelProviderCalls

  queue_as :default

  # Runs every minute. Expiring an order can call Stripe (check whether the
  # payment already succeeded, then cancel the PaymentIntent), so stop starting
  # new orders after this long and leave the rest for the next run. Holds stop
  # counting against inventory at expires_at whether or not this job has run
  # (InventoryHold.current), so a deferred order never blocks buyers.
  RUN_BUDGET = 45.seconds

  RESERVES_UNTIL_RELEASE_SQL = <<~SQL.squish.freeze
    orders.payment_method IN (#{Order::ONLINE_DOOR_CARD_METHODS.map { |method| "'#{method}'" }.join(", ")})
    OR EXISTS (SELECT 1 FROM seat_hold_sessions WHERE seat_hold_sessions.order_id = orders.id)
    OR EXISTS (SELECT 1 FROM promo_redemptions WHERE promo_redemptions.order_id = orders.id)
    OR EXISTS (SELECT 1 FROM waitlist_offers WHERE waitlist_offers.order_id = orders.id)
  SQL

  # Orders whose Stripe calls run at once. Each order costs two provider round
  # trips (about 250-300 ms each from Singapore), which capped a serial run at
  # about 65 orders a minute (docs/qa/hosted-rush-2026-11-30, finding 6).
  #
  # Only the network steps run in parallel. Every database transaction that
  # locks the event or the order still runs one at a time on the job's own
  # thread, in the same lock order as before, so the extra threads only run
  # short reads and single-row payment bookkeeping (the cancel follow-up
  # columns, an exception when a cancel fails), never a lock above the
  # payment. Stripe test mode allows about 25 requests a second in total,
  # so keep this low on test-mode load runs.
  DEFAULT_PROVIDER_CONCURRENCY = 4
  MAX_PROVIDER_CONCURRENCY = 16

  def self.provider_concurrency
    value = ENV.fetch("EXPIRY_PROVIDER_CONCURRENCY", DEFAULT_PROVIDER_CONCURRENCY.to_s)
    value.match?(/\A[1-9]\d*\z/) ? [value.to_i, MAX_PROVIDER_CONCURRENCY].min : DEFAULT_PROVIDER_CONCURRENCY
  end

  # Each run first retries cancels that failed or never ran
  # (ProviderCancelFollowUpJob, inline, in its own ProviderCancelFollowUpJob::
  # RUN_BUDGET slice), so an expiry backlog can never starve a refund. Then it
  # expires due orders until `budget` after the run started.
  #
  # The budget is checked before each batch. A batch already started is
  # bounded by its provider timeouts: lookups run in parallel and each stops
  # at OrderLifecycle::PROVIDER_CHECK_TIMEOUT (5 s), the releases are short
  # database transactions, and the cancels run in parallel and each stops at
  # EXPIRY_PROVIDER_CANCEL_TIMEOUT (10 s; a timed-out cancel is retried by the
  # next run's follow-ups). So a run ends within about budget + 15 s, and an
  # overlapping next run is safe (only a locked recheck that still sees the
  # order pending releases it; follow-ups claim each payment with a lease).
  def perform(now = Time.current, budget: RUN_BUDGET, concurrency: self.class.provider_concurrency)
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    over_budget = -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) - started >= budget.to_f }
    follow_up_cancels(now, concurrency)
    # A plain ticket order's holds stop counting at expires_at, so clearing it
    # a little later costs no buyer anything. Waiting until no cached public
    # page can still count its holds (InventoryHold::PUBLIC_RELEASE_LOOKBACK)
    # lets the release skip invalidating the public event cache, which keeps
    # listings warm while abandoned checkouts are cleared during a sale.
    # Orders holding something that stays reserved until release (an assigned
    # seat's blocking hold, a capped promo use, a claimed waitlist offer) and
    # box office card sales, where staff wait at the counter, are cleared as
    # soon as they lapse.
    pending = Order.pending
    due = pending.where(expires_at: ..(now - InventoryHold::PUBLIC_RELEASE_LOOKBACK))
      .or(pending.where(expires_at: ..now).where(RESERVES_UNTIL_RELEASE_SQL))
    deferred = 0
    @lookups_deferred = 0
    # Start each run at a random point in the due orders and wrap around, so
    # orders whose Stripe lookups keep timing out (and stay pending) can't
    # use up every run's budget ahead of the same later orders. The first
    # batch always starts, so every run makes progress however long the
    # follow-ups took.
    ids = rotated(due.order(:id).pluck(:id))
    ids.each_slice(concurrency).with_index do |slice, index|
      if index.positive? && over_budget.call
        deferred = ids.size - (index * concurrency)
        break
      end

      orders = Order.where(id: slice).index_by(&:id)
      expire_batch(slice.filter_map { |id| orders[id] }, now)
    end
    if deferred.positive?
      Rails.logger.warn({ event: "order_expiry_budget_exhausted", deferred_orders: deferred,
        budget_seconds: budget.to_f }.to_json)
    end
    if @lookups_deferred.positive?
      Rails.logger.warn({ event: "order_expiry_lookups_deferred", deferred_orders: @lookups_deferred }.to_json)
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
  # expire! raises. A check Stripe could not answer (ProviderCheckUnavailable,
  # already logged per order) or the thread pool could not start
  # (ParallelProviderCalls::Unavailable) is counted, not reported to Sentry.
  # A cancel the pool could not start is left to the cancel follow-up, which
  # the release stamped due.
  def expire_batch(orders, now)
    checks = in_parallel(orders) { |order| Commerce::OrderLifecycle.expiry_provider_check(order, at: now) }
    cancellations = []
    orders.zip(checks).each do |order, (check, check_error)|
      if [Commerce::OrderLifecycle::ProviderCheckUnavailable, ParallelProviderCalls::Unavailable].any? { |kind| check_error.is_a?(kind) }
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
      report_failure(cancellations[index].first, error) if error && !error.is_a?(ParallelProviderCalls::Unavailable)
    end
  end

  def rotated(ids)
    ids.empty? ? ids : ids.rotate(Random.rand(ids.size))
  end

  def follow_up_cancels(now, concurrency)
    ProviderCancelFollowUpJob.new.perform(now,
      concurrency: [concurrency, ProviderCancelFollowUpJob.provider_concurrency].min)
  rescue StandardError => e
    Sentry.capture_exception(e)
    Rails.logger.error({ event: "provider_cancel_follow_up_run_failed", error_class: e.class.name }.to_json)
  end

  def report_failure(order, error)
    Sentry.capture_exception(error)
    Rails.logger.error({ event: "order_expiry_failed", order_id: order.id, error_class: error.class.name }.to_json)
  end
end

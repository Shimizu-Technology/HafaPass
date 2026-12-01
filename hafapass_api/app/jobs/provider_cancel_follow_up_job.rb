# frozen_string_literal: true

# Retries PaymentIntent cancels that failed or never ran after an order was
# released (Commerce::ProviderCancelFollowUp). ExpireInventoryHoldsJob runs it
# inline at the start of every run, in its own slice of time, so a backlog of
# lapsed orders can never starve it: a released buyer whose payment Stripe
# still holds is cancelled, or refunded if it captured, every minute. It is not
# scheduled separately: one job per minute on the default queue keeps the
# worker, the scheduler's task list and the Stripe request rate as before.
#
# Each payment is claimed with a compare-and-set lease before any Stripe call,
# so overlapping runs (a slow run and the next minute's) never work the same
# payment, and a stale run's writes are no-ops.
class ProviderCancelFollowUpJob < ApplicationJob
  include ParallelProviderCalls

  queue_as :default

  # Stop starting new batches after this long. A started batch ends within its
  # provider timeouts (5 s lookups, 10 s cancels), well inside the 2 minute
  # ProviderCancelFollowUp::LEASE. At four payments per batch of about 1 s,
  # this clears roughly 40 payments a run; normally none are due.
  RUN_BUDGET = 10.seconds
  # Due payments considered per run. Normally none are due.
  LIMIT = 200

  # Payments whose Stripe calls run at once: each makes up to two calls of
  # about 250-300 ms, so four threads stay near 15 requests a second. It runs
  # before expiry's own Stripe calls, never alongside them. Stripe allows about
  # 25 a second per endpoint (test mode: about 25 in total), so this is capped
  # at four; set
  # PROVIDER_CANCEL_FOLLOW_UP_CONCURRENCY lower for test-mode load runs.
  DEFAULT_PROVIDER_CONCURRENCY = 4
  MAX_PROVIDER_CONCURRENCY = 4

  def self.provider_concurrency
    value = ENV.fetch("PROVIDER_CANCEL_FOLLOW_UP_CONCURRENCY", DEFAULT_PROVIDER_CONCURRENCY.to_s)
    value.match?(/\A[1-9]\d*\z/) ? [value.to_i, MAX_PROVIDER_CONCURRENCY].min : DEFAULT_PROVIDER_CONCURRENCY
  end

  # Three steps per batch: claim and look up in parallel, settle on this
  # thread (a succeeded payment is completed under the usual event -> order
  # locks, then refunded), cancel in parallel.
  def perform(now = Time.current, budget: RUN_BUDGET, concurrency: self.class.provider_concurrency)
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    payments = Commerce::ProviderCancelFollowUp.due(at: now).limit(LIMIT).to_a
    payments.each_slice(concurrency).with_index do |batch, index|
      if Process.clock_gettime(Process::CLOCK_MONOTONIC) - started >= budget.to_f
        Rails.logger.warn({ event: "provider_cancel_follow_up_budget_exhausted",
          deferred_payments: payments.size - (index * concurrency), budget_seconds: budget.to_f }.to_json)
        break
      end

      follow_up_batch(batch, now)
    end
  end

  private

  def follow_up_batch(payments, now)
    checks = in_parallel(payments) { |payment| Commerce::ProviderCancelFollowUp.check(payment, at: now) }
    to_cancel = []
    payments.zip(checks).each do |payment, (check, error)|
      # Never ran, so never claimed: the payment stays due for the next run.
      next if error.is_a?(ParallelProviderCalls::Unavailable)
      raise error if error
      next unless check

      to_cancel << check if Commerce::ProviderCancelFollowUp.settle!(check)
    rescue StandardError => e
      report_failure(payment, e, check)
    end
    # A cancel the pool could not start never reached Stripe, so it isn't a
    # failure (failed! would open a finance exception that blocks the payout).
    # Its lease lapses and the next run retries it.
    in_parallel(to_cancel) { |check| Commerce::ProviderCancelFollowUp.cancel!(check) }.each_with_index do |(_, error), index|
      next if error.nil? || error.is_a?(ParallelProviderCalls::Unavailable)

      report_failure(to_cancel[index].payment, error, to_cancel[index])
    end
  end

  # An unexpected error still gets the lease-guarded backoff and the finance
  # exception, instead of retrying every LEASE with no record.
  def report_failure(payment, error, check = nil)
    Sentry.capture_exception(error)
    Rails.logger.error({ event: "provider_cancel_follow_up_error", payment_id: payment.id, error_class: error.class.name }.to_json)
    return unless check

    Commerce::ProviderCancelFollowUp.failed!(payment, error, attempt: check.attempt, lease: check.lease)
  rescue StandardError => e
    Rails.logger.error({ event: "provider_cancel_follow_up_error", payment_id: payment.id, error_class: e.class.name }.to_json)
  end
end

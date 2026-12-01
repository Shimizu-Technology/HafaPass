# frozen_string_literal: true

require "timeout"

module Commerce
  # Finishes a released order's PaymentIntent cancel that failed (a Stripe
  # 429, a timeout) or never ran (the process stopped between the release's
  # commit and the cancel). The release stamps payments.provider_cancel_due_at
  # in its own UPDATE; a successful cancel clears it. ExpireInventoryHoldsJob
  # retries every due payment, with backoff, until Stripe reports the intent
  # cancelled or succeeded:
  #
  # - succeeded: the buyer paid after all. OrderLifecycle.complete! with
  #   late_completion records the capture on the released order and queues
  #   its refund (LateCaptureRefundJob), exactly as a late success webhook
  #   does. The intent is never cancelled.
  # - canceled: done. A provider_payment_cancel_failed exception for the
  #   payment is resolved.
  # - anything else: cancel it now, then the same as canceled.
  #
  # Each step asks Stripe first, so a cancel is never sent for an intent seen
  # succeeded. Stripe also refuses to cancel a succeeded intent; that refusal
  # is just another failure, and the next attempt finds the success.
  #
  # Leases: a run claims a payment by moving its stamp to a lease time and
  # bumping provider_cancel_attempts in one compare-and-set. The pair
  # (stamp, attempts) is the lease. Every later write by that run (settled,
  # failed) is conditional on the row still holding exactly that pair, so a
  # run whose lease expired and was taken over can never restore a stamp,
  # lower the attempt count or open an exception after the new owner
  # settled the payment: its writes match no row. The release's own first
  # cancel (attempt 0, no lease) writes only while no run has claimed the
  # payment (provider_cancel_attempts = 0).
  class ProviderCancelFollowUp
    # The release's own post-commit cancel normally clears the stamp within a
    # second; the follow-up only acts on payments still stamped after this.
    FIRST_RETRY_AFTER = 2.minutes
    # A run claims a due payment by moving its stamp this far ahead, so an
    # overlapping run skips it and a run that dies mid-step frees it again.
    LEASE = 2.minutes
    MAX_BACKOFF = 1.hour
    # Only intents HåfaPass can look up and cancel (no simulated payments,
    # no box-office checkout sessions).
    ELIGIBLE_SQL = "payments.provider = 'stripe' AND payments.provider_payment_id IS NOT NULL " \
      "AND payments.provider_environment IN ('test', 'live')"
    CANCEL_FAILED_CODE = "provider_payment_cancel_failed"
    PROVIDER_ERRORS = [Stripe::StripeError, StripeService::PaymentError, IOError, Timeout::Error].freeze

    # The claim a run holds on a payment: the stamp it wrote and the attempt
    # number it set.
    Lease = Data.define(:due_at, :attempt) do
      def scope(payment_id)
        Payment.where(id: payment_id, provider_cancel_due_at: due_at, provider_cancel_attempts: attempt)
      end
    end

    # One payment's state between the steps. error is the lookup failure.
    Check = Data.define(:payment, :lease, :intent, :error) do
      def attempt = lease.attempt
    end

    class << self
      def eligible?(payment)
        payment.provider == "stripe" && payment.provider_payment_id.present? &&
          %w[test live].include?(payment.provider_environment)
      end

      def due(at: Time.current)
        Payment.where(provider_cancel_due_at: ..at).order(:provider_cancel_due_at, :id)
      end

      # Step 1. Thread safe, no locks held across the network call. Returns
      # nil when another run claimed the payment first. The lease runs from
      # now even when `at` is older (a job that waited in the queue).
      def check(payment, at: Time.current)
        lease = Lease.new(due_at: ([at, Time.current].max + LEASE).floor(6), attempt: payment.provider_cancel_attempts + 1)
        claimed = Payment.where(id: payment.id, provider_cancel_due_at: payment.provider_cancel_due_at,
          provider_cancel_attempts: payment.provider_cancel_attempts)
          .update_all(provider_cancel_due_at: lease.due_at, provider_cancel_attempts: lease.attempt)
        return if claimed.zero?

        lookup(payment, lease)
      end

      # Step 2, on the job's own thread: a succeeded intent is completed under
      # the usual event -> order locks. Returns true when the intent still has
      # to be cancelled (step 3). Does nothing once the lease is lost.
      def settle!(check)
        payment = check.payment
        if check.error
          failed!(payment, check.error, attempt: check.attempt, lease: check.lease)
          return false
        end
        return stale(payment, check.attempt, "settle") unless check.lease.scope(payment.id).exists?

        intent = check.intent
        case intent.status.to_s
        when "succeeded"
          OrderLifecycle.complete!(Order.find(payment.order_id), payment: Payment.find(payment.id),
            provider_amount_cents: intent.amount_received, provider_currency: intent.currency, late_completion: true,
            provider_lookup: { provider_object_id: intent.id, livemode: intent.livemode })
          log(payment, check.attempt, "succeeded") if settled!(payment, lease: check.lease)
          false
        when "canceled"
          log(payment, check.attempt, "cancelled") if settled!(payment, resolve: true, lease: check.lease)
          false
        else
          true
        end
      end

      # Step 3. Thread safe, network only.
      def cancel!(check)
        payment = check.payment
        return stale(payment, check.attempt, "cancel") unless check.lease.scope(payment.id).exists?

        Timeout.timeout(OrderLifecycle::EXPIRY_PROVIDER_CANCEL_TIMEOUT) do
          StripeService.cancel_payment_intent(payment.provider_payment_id,
            idempotency_key: "cancel:payment:#{payment.id}:retry:#{check.attempt}", payment: payment)
        end
        log(payment, check.attempt, "cancelled") if settled!(payment, resolve: true, lease: check.lease)
      rescue *PROVIDER_ERRORS => e
        failed!(payment, e, attempt: check.attempt, lease: check.lease)
      end

      # The intent is cancelled or its success recorded: nothing left to do.
      # Returns false, writing nothing, when the caller no longer owns the
      # payment (see Leases above).
      #
      # Open cancel failures are resolved before the stamp is cleared: if
      # resolving raises, the payment stays due and the next run (which reads
      # the cancelled intent and sends no second cancel) finishes it. Resolving
      # is true whoever owns the payment, since Stripe confirmed the cancel.
      # (No transaction: holding the payment row while the exception's audit
      # share-locks the order would invert event -> order -> payment.)
      def settled!(payment, resolve: false, lease: nil)
        return stale(payment, lease&.attempt || 0, "settled") unless owned(payment, lease).where.not(provider_cancel_due_at: nil).exists?

        resolve_cancel_failures!(payment) if resolve
        cleared = owned(payment, lease).where.not(provider_cancel_due_at: nil).update_all(provider_cancel_due_at: nil)
        return stale(payment, lease&.attempt || 0, "settled") if cleared.zero?

        true
      end

      # Schedules the next attempt. The first failure for a payment opens one
      # provider_payment_cancel_failed exception (finance can see an intent
      # that may still be live) and reports to Sentry; retries only log.
      # Writes nothing when the caller no longer owns the payment.
      def failed!(payment, error, attempt:, lease: nil)
        next_at = (Time.current + backoff(attempt)).floor(6) if eligible?(payment)
        opened = false
        owner = true
        # One short transaction, locking the order before the payment as
        # everywhere else (event -> order -> payment): the conditional update
        # and the exception insert commit together, so a run that lost its
        # lease (even one that stalled mid-way) can never open an exception
        # for a payment a newer owner settled. An open exception blocks the
        # organizer's payout, so a false one isn't harmless.
        Payment.transaction do
          Order.lock("FOR NO KEY UPDATE").find(payment.order_id)
          if next_at && owned(payment, lease).update_all(provider_cancel_due_at: next_at, provider_cancel_attempts: attempt).zero?
            owner = false
          elsif !ReconciliationException.open.exists?(payment_id: payment.id, code: CANCEL_FAILED_CODE)
            ReconciliationException.create!(order_id: payment.order_id, payment: payment, code: CANCEL_FAILED_CODE,
              details: { error_class: error.class.name })
            opened = true
          end
        end
        return stale(payment, attempt, "failed") unless owner

        Sentry.capture_exception(error) if opened
        Rails.logger.warn({ event: "provider_cancel_follow_up_failed", payment_id: payment.id, attempt: attempt,
          error_class: error.class.name, next_attempt_at: next_at&.iso8601 }.to_json)
      end

      def backoff(attempt)
        [FIRST_RETRY_AFTER * (2**[attempt, 10].min), MAX_BACKOFF].min
      end

      private

      # Any error once the payment is claimed (a provider error, or anything
      # else) comes back as the check's error, so settle! sends it through
      # failed! with this run's lease: backoff and the finance exception,
      # not a bare retry every LEASE.
      def lookup(payment, lease)
        intent = Timeout.timeout(OrderLifecycle::PROVIDER_CHECK_TIMEOUT) { StripeService.retrieve_payment_intent(payment) }
        unless intent.id == payment.provider_payment_id && intent.livemode == (payment.provider_environment == "live")
          raise StripeService::PaymentError, "Provider returned a different payment intent"
        end

        Check.new(payment: payment, lease: lease, intent: intent, error: nil)
      rescue StandardError => e
        Check.new(payment: payment, lease: lease, intent: nil, error: e)
      end

      # The row as this caller last left it: its lease, or for the release's
      # own first cancel, not yet claimed by any run.
      def owned(payment, lease)
        lease ? lease.scope(payment.id) : Payment.where(id: payment.id, provider_cancel_attempts: 0)
      end

      def stale(payment, attempt, step)
        Rails.logger.info({ event: "provider_cancel_follow_up_stale", payment_id: payment.id, attempt: attempt,
          step: step }.to_json)
        false
      end

      def resolve_cancel_failures!(payment)
        ReconciliationException.open.where(payment_id: payment.id, code: CANCEL_FAILED_CODE).find_each do |issue|
          issue.resolve!
          order = issue.order || payment.order
          AuditLogger.record!(action: "reconciliation_exception.resolved", auditable: issue,
            organization: order.event.organization, event: order.event, source: "system", outcome: "succeeded",
            deduplication_key: "reconciliation_exception:#{issue.id}:resolved", after_data: { status: "resolved" },
            metadata: { code: issue.code, order_id: order.id, payment_id: payment.id,
              note: "Stripe confirmed the payment intent cancelled" })
        end
      end

      def log(payment, attempt, outcome)
        Rails.logger.info({ event: "provider_cancel_follow_up", payment_id: payment.id, attempt: attempt,
          outcome: outcome }.to_json)
      end
    end
  end
end

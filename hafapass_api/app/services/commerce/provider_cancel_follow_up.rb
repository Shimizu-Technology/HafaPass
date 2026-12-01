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

    # One payment's state between the steps. error is the lookup failure.
    Check = Data.define(:payment, :attempt, :intent, :error)

    class << self
      def eligible?(payment)
        payment.provider == "stripe" && payment.provider_payment_id.present? &&
          %w[test live].include?(payment.provider_environment)
      end

      def due(at: Time.current)
        Payment.where(provider_cancel_due_at: ..at).order(:provider_cancel_due_at, :id)
      end

      # Step 1. Thread safe, no locks held across the network call. Returns
      # nil when another run claimed the payment first.
      def check(payment, at: Time.current)
        attempt = payment.provider_cancel_attempts + 1
        claimed = Payment.where(id: payment.id, provider_cancel_due_at: payment.provider_cancel_due_at)
          .update_all(provider_cancel_due_at: at + LEASE, provider_cancel_attempts: attempt)
        return if claimed.zero?

        intent = Timeout.timeout(OrderLifecycle::PROVIDER_CHECK_TIMEOUT) { StripeService.retrieve_payment_intent(payment) }
        unless intent.id == payment.provider_payment_id && intent.livemode == (payment.provider_environment == "live")
          raise StripeService::PaymentError, "Provider returned a different payment intent"
        end

        Check.new(payment: payment, attempt: attempt, intent: intent, error: nil)
      rescue *PROVIDER_ERRORS => e
        Check.new(payment: payment, attempt: attempt, intent: nil, error: e)
      end

      # Step 2, on the job's own thread: a succeeded intent is completed under
      # the usual event -> order locks. Returns true when the intent still has
      # to be cancelled (step 3).
      def settle!(check)
        payment = check.payment
        if check.error
          failed!(payment, check.error, attempt: check.attempt)
          return false
        end

        intent = check.intent
        case intent.status.to_s
        when "succeeded"
          OrderLifecycle.complete!(Order.find(payment.order_id), payment: Payment.find(payment.id),
            provider_amount_cents: intent.amount_received, provider_currency: intent.currency, late_completion: true,
            provider_lookup: { provider_object_id: intent.id, livemode: intent.livemode })
          settled!(payment)
          log(payment, check.attempt, "succeeded")
          false
        when "canceled"
          settled!(payment, resolve: true)
          log(payment, check.attempt, "cancelled")
          false
        else
          true
        end
      end

      # Step 3. Thread safe, network only.
      def cancel!(check)
        payment = check.payment
        Timeout.timeout(OrderLifecycle::EXPIRY_PROVIDER_CANCEL_TIMEOUT) do
          StripeService.cancel_payment_intent(payment.provider_payment_id,
            idempotency_key: "cancel:payment:#{payment.id}:retry:#{check.attempt}", payment: payment)
        end
        settled!(payment, resolve: true)
        log(payment, check.attempt, "cancelled")
      rescue *PROVIDER_ERRORS => e
        failed!(payment, e, attempt: check.attempt)
      end

      # The intent is cancelled or its success recorded: nothing left to do.
      def settled!(payment, resolve: false)
        Payment.where(id: payment.id).where.not(provider_cancel_due_at: nil).update_all(provider_cancel_due_at: nil)
        resolve_cancel_failures!(payment) if resolve
      end

      # Schedules the next attempt. The first failure for a payment opens one
      # provider_payment_cancel_failed exception (finance can see an intent
      # that may still be live) and reports to Sentry; retries only log.
      def failed!(payment, error, attempt:)
        next_at = Time.current + backoff(attempt) if eligible?(payment)
        Payment.where(id: payment.id).update_all(provider_cancel_due_at: next_at, provider_cancel_attempts: attempt) if next_at
        opened = false
        unless ReconciliationException.open.exists?(payment_id: payment.id, code: CANCEL_FAILED_CODE)
          ReconciliationException.create!(order_id: payment.order_id, payment: payment, code: CANCEL_FAILED_CODE,
            details: { error_class: error.class.name })
          opened = true
        end
        Sentry.capture_exception(error) if opened
        Rails.logger.warn({ event: "provider_cancel_follow_up_failed", payment_id: payment.id, attempt: attempt,
          error_class: error.class.name, next_attempt_at: next_at&.iso8601 }.to_json)
      end

      def backoff(attempt)
        [FIRST_RETRY_AFTER * (2**[attempt, 10].min), MAX_BACKOFF].min
      end

      private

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

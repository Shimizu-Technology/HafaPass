# frozen_string_literal: true

require "timeout"

module Commerce
  class PaymentRecovery
    class RecoveryError < StandardError; end
    Result = Data.define(:order, :payment_intent, :payment_state, :publishable_key)
    RESUMABLE = %w[requires_payment_method requires_confirmation requires_action].freeze
    # Provider states that complete or fail the order (OrderLifecycle), which
    # needs the event context. Every other state only reads the reservation
    # and records the provider status on the payment, so it takes the order
    # row alone and never waits behind the event's checkouts.
    LIFECYCLE_STATES = %w[succeeded canceled].freeze
    PROVIDER_REQUEST_TIMEOUT = 30.seconds

    def self.call(order:)
      new(order).call
    end

    def initialize(order)
      @order = order
    end

    def call
      if @order.online_door_card?
        raise RecoveryError, "This payment is managed by the event box office."
      end

      card_policy_blocked = false
      expired = false
      # Read-only: the order lock keeps the order, its holds and payment
      # consistent (every writer of those takes the order lock).
      snapshot = OrderLifecycle.with_order_only_lock!(@order) do
        payment = @order.payments.order(:id).last
        return result(nil, nil) unless @order.pending?
        if @order.expires_at.present? && @order.expires_at <= Time.current
          expired = true
          next
        end
        verify_reservation!
        unless payment&.provider == "stripe" && payment.provider_payment_id.present? && payment.pending?
          raise RecoveryError, "Payment setup is incomplete; retry the original checkout request"
        end
        { payment_id: payment.id, provider_id: payment.provider_payment_id }
      end
      return expire_reservation! if expired

      payment = Payment.find(snapshot.fetch(:payment_id))
      # Account verification and provider retrieval must not hold the order's
      # row lock. Reload the reservation and exact payment identity afterwards.
      intent = Timeout.timeout(PROVIDER_REQUEST_TIMEOUT) { StripeService.retrieve_payment_intent(payment) }
      # Activate any due fee change now, holding no lock. Inside the order-only
      # lock below the policy checks read settings without activating
      # (SiteSetting.activate_due_fee_changes!): activation locks site
      # settings and audits each organization, and a waitlist order's cancel
      # holds its organization while it waits for this order.
      SiteSetting.instance
      # Only a succeeded or canceled intent reaches complete!/fail! below, and
      # those take event -> order. Decide the lock from the same status the
      # block branches on; with_order_only_lock! raises if that ever drifts.
      lock = LIFECYCLE_STATES.include?(intent.status) ? :with_order_lock! : :with_order_only_lock!
      recovery = OrderLifecycle.public_send(lock, @order) do
        payment = @order.payments.order(:id).last
        payment&.lock!
        return result(nil, nil) unless @order.pending?
        if @order.expires_at.present? && @order.expires_at <= Time.current
          expired = true
          next
        end
        verify_reservation!
        unless payment&.pending? && payment.id == snapshot[:payment_id] && payment.provider_payment_id == snapshot[:provider_id]
          raise RecoveryError, "Payment setup changed during recovery; retry the original checkout request"
        end
        unless payment.amount_cents == @order.total_cents && payment.currency == @order.currency &&
            intent.id == payment.provider_payment_id && intent.amount == payment.amount_cents &&
            intent.currency.to_s.downcase == payment.currency &&
            intent.livemode == (payment.provider_environment == "live")
          raise RecoveryError, "Payment details do not match this order; contact support"
        end
        state = intent.status
        payment.update!(provider_payload: payment.provider_payload.to_h.merge("status" => state))
        if state == "succeeded"
          OrderLifecycle.complete!(@order, payment: payment, provider_amount_cents: intent.amount_received,
            provider_currency: intent.currency, provider_lookup: { provider_object_id: intent.id, livemode: intent.livemode })
        elsif state == "canceled"
          OrderLifecycle.fail!(@order, payment: payment, reason: "payment_cancelled")
        end
        resumable = @order.pending? && RESUMABLE.include?(state) && @order.expires_at&.future?
        if resumable && (!@order.event.sales_open? || (Rails.env.production? && !PolicyRegistry.production_approved?))
          raise RecoveryError, "Payment confirmation is unavailable for this event; contact support"
        end
        if resumable && payment.provider_environment == "live" && !SiteSetting.instance.can_enable_live?
          raise RecoveryError, "Live payment confirmation is unavailable; contact support"
        end
        if resumable && !StripeService.card_only_intent?(intent)
          StripeService.record_card_policy_mismatch!(payment)
          card_policy_blocked = true
          next
        end
        key = StripeService.publishable_key(payment: payment)
        raise RecoveryError, "Payment configuration is unavailable; contact support" if resumable && key.blank?

        result(resumable ? intent : nil, state, key)
      end
      return expire_reservation! if expired

      # Raise only after committing the reconciliation hold; raising inside the
      # order lock transaction would roll the evidence back.
      if card_policy_blocked
        raise RecoveryError, "This saved payment configuration needs support review. No additional payment was submitted"
      end
      recovery
    rescue Stripe::StripeError, StripeService::PaymentError, IOError, Timeout::Error => e
      raise RecoveryError, e.message
    end

    private

    def verify_reservation!
      unless @order.expires_at&.future? && @order.inventory_holds.active.exists? &&
          !@order.inventory_holds.active.where("expires_at <= ?", Time.current).exists?
        raise RecoveryError, "The ticket reservation is unavailable; contact support"
      end
    end

    # A lapsed reservation. expire! leaves the order pending when Stripe could
    # not say whether it was paid; the expiry job retries it.
    def expire_reservation!
      OrderLifecycle.expire!(@order)
      result(nil, nil)
    end

    def result(intent, state, key = nil)
      Result.new(order: @order.reload, payment_intent: intent, payment_state: state, publishable_key: key)
    end
  end
end

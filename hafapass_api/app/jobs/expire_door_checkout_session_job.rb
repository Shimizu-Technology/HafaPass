# frozen_string_literal: true

require "timeout"

class ExpireDoorCheckoutSessionJob < ApplicationJob
  retry_on Stripe::StripeError, StripeService::PaymentError, IOError, Timeout::Error,
    wait: :polynomially_longer, attempts: 5

  def perform(payment_id)
    payment = Payment.find_by(id: payment_id)
    return unless payment&.order&.online_door_card?
    order = payment.order
    return unless order.expired? || order.cancelled?
    sale = Commerce::OnlineDoorSale
    return if sale.provider_closed?(order)

    if payment.stripe_checkout_session_id.blank?
      checked_at = Time.current
      session = Timeout.timeout(sale::PROVIDER_TIMEOUT) { sale.lookup_session!(payment) }
      unless session
        deadline = sale.setup_hold_deadline(order)
        if checked_at < deadline
          # A cancelled reservation may still have a create request in flight.
          self.class.set(wait_until: deadline).perform_later(payment_id)
        else
          sale.confirm_session_absent!(payment, checked_at: checked_at)
        end
        return
      end

      sale.remember_session!(order, payment, session)
      return if session.status == "complete"
      if session.status == "expired" && session.payment_status == "unpaid"
        sale.record_session_closed!(payment, session_id: session.id)
        return
      end
    end

    session = Timeout.timeout(sale::PROVIDER_TIMEOUT) do
      StripeService.expire_door_checkout_session(payment: payment, session_id: payment.stripe_checkout_session_id)
    end
    unless session.id == payment.stripe_checkout_session_id && session.livemode == (payment.provider_environment == "live")
      raise StripeService::PaymentError, "Stripe did not confirm the door session identity"
    end
    return if session.status == "complete"
    unless session.status == "expired" && session.payment_status == "unpaid"
      raise StripeService::PaymentError, "Stripe did not confirm the door session is closed and unpaid"
    end

    sale.record_session_closed!(payment, session_id: session.id)
  end
end

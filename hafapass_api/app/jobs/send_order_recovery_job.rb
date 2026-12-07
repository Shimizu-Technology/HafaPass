# frozen_string_literal: true

class SendOrderRecoveryJob < ApplicationJob
  queue_as :emails

  retry_on StandardError, wait: :polynomially_longer, attempts: 5

  def perform(order_id, delivery_id)
    order = Order.find_by(id: order_id)
    delivery = MessageDelivery.find_by(id: delivery_id)
    return unless order && delivery

    delivery.update!(attempts: delivery.attempts + 1)
    EmailService.send_order_recovery(order)
    delivery.with_lock do
      now = Time.current
      delivery.update_with_finalization!({ status: :sent, sent_at: now, last_error: nil }, now: now)
    end
  rescue => e
    delivery&.update!(status: :failed, last_error: e.message)
    raise
  end
end

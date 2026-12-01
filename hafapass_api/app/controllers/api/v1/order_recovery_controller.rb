# frozen_string_literal: true

class Api::V1::OrderRecoveryController < ApplicationController
  skip_before_action :authenticate_user!

  RECOVERY_COOLDOWN = OrderRecoveryRequestJob::RECOVERY_COOLDOWN
  MAX_RECOVERY_ORDERS = OrderRecoveryRequestJob::MAX_RECOVERY_ORDERS
  # Rack::Attack only reads this much of a body to key the per-email throttles,
  # so recovery refuses anything larger instead of letting it skip them.
  MAX_BODY_BYTES = OrderRecoveryParams::MAX_BODY_BYTES
  GENERIC_RESPONSE = {
    message: "If those details match an order, a secure access link has been sent."
  }.freeze

  def create
    parsed = OrderRecoveryParams.extract(request)
    return head(:content_too_large) if parsed.too_large?

    if parsed.buyer_email.present?
      enqueue_recovery_request(email: parsed.buyer_email, reference: parsed.reference)
    end

    render json: GENERIC_RESPONSE, status: :accepted
  end

  private

  def enqueue_recovery_request(email:, reference:)
    OrderRecoveryRequestJob.perform_later(
      email: email,
      reference: reference,
      request_id: SecureRandom.uuid
    )
  rescue StandardError => e
    # Recovery must remain enumeration-safe even when the job queue is
    # temporarily unavailable. Never expose whether the order matched.
    Rails.logger.error("[OrderRecovery] Unable to queue recovery: #{e.class}")
  end
end

# frozen_string_literal: true

class Api::V1::OrderRecoveryController < ApplicationController
  skip_before_action :authenticate_user!

  RECOVERY_COOLDOWN = 2.minutes
  MAX_RECOVERY_ORDERS = 25
  # Rack::Attack only reads this much of a JSON body to key the per-email throttles,
  # so recovery refuses anything larger instead of letting it skip them.
  MAX_BODY_BYTES = 16_384
  GENERIC_RESPONSE = {
    message: "If those details match an order, a secure access link has been sent."
  }.freeze

  def create
    return head(:content_too_large) if request.raw_post.to_s.bytesize > MAX_BODY_BYTES

    reference = params[:reference].to_s.strip.upcase
    email = params[:buyer_email].to_s.strip.downcase

    if email.present?
      orders = find_recoverable_orders(email: email, reference: reference)
      queue_recovery(orders, email: email) if orders.any?
    end

    render json: GENERIC_RESPONSE, status: :accepted
  end

  private

  def find_recoverable_orders(email:, reference:)
    scope = Order.where(user_id: nil).where("LOWER(BTRIM(buyer_email)) = ?", email)
    if reference.present?
      scope.where(reference: reference).limit(1).to_a
    else
      scope.where.not(status: :expired)
        .includes(:event)
        .order(created_at: :desc, id: :desc)
        .limit(MAX_RECOVERY_ORDERS)
        .to_a
    end
  end

  def recovery_allowed_for_email?(email)
    !MessageDelivery.where(template: "order_recovery")
      .where(status: [:queued, :sent])
      .where("LOWER(recipient) = ?", email)
      .where(created_at: RECOVERY_COOLDOWN.ago..)
      .exists?
  end

  def queue_recovery(orders, email:)
    Order.transaction do
      # Serialize requests for one inbox before the cooldown check: requests with
      # different references lock different orders, so the order locks alone would
      # let both pass the cooldown. Taken before any order lock (docs/LOCKING.md).
      Order.connection.select_value(Order.sanitize_sql_array(
        ["SELECT 1 FROM pg_advisory_xact_lock(hashtext(?))", "order_recovery_email:#{email}"]
      ))
      locked = orders.sort_by(&:id).map(&:lock!)
      return unless recovery_allowed_for_email?(email)

      locked.each do |order|
        # Knowing an email (or reference + email) must not revoke the buyer's existing
        # links. Rotate only to restore access after an explicit revocation.
        GuestOrderAccess.issue!(order, rotate: order.guest_access_revoked_at.present?)
      end

      if locked.size == 1
        EmailService.send_order_recovery_async(locked.first)
      else
        locked_by_id = locked.index_by(&:id)
        ordered = orders.filter_map { |order| locked_by_id[order.id] }
        EmailService.send_order_recovery_async(ordered)
      end
    end
  rescue StandardError => e
    # Recovery must remain enumeration-safe even when the mail queue is
    # temporarily unavailable. Never expose whether the order matched.
    Rails.logger.error("[OrderRecovery] Unable to queue recovery: #{e.class}")
  end
end

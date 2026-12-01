# frozen_string_literal: true

class OrderRecoveryRequestJob < ApplicationJob
  queue_as :emails

  RECOVERY_COOLDOWN = 2.minutes
  MAX_RECOVERY_ORDERS = 100

  retry_on ActiveRecord::Deadlocked, ActiveRecord::SerializationFailure, wait: :polynomially_longer, attempts: 5

  def perform(email:, reference: nil)
    normalized_email = email.to_s.strip.downcase
    normalized_reference = reference.to_s.strip.upcase.presence
    return if normalized_email.blank?

    Order.transaction do
      # Lock order (docs/LOCKING.md):
      # 1. Per-email transaction advisory lock (serializes same-inbox recovery requests
      #    so the cooldown check sees the prior request's committed delivery).
      # 2. Involved event rows sorted by ascending ID (FOR KEY SHARE, Rank 2), matching
      #    the implicit event FK lock taken by MessageDelivery insert and keeping events
      #    ahead of orders (Rank 3) so concurrent GuestPurchaseRecovery cannot deadlock.
      # 3. Matched guest order rows sorted by ascending ID (FOR UPDATE, Rank 3).
      # 4. MessageDelivery insert (re-acquires already-held event and order locks).
      Order.connection.select_value(Order.sanitize_sql_array(
        ["SELECT 1 FROM pg_advisory_xact_lock(hashtext(?))", "order_recovery_email:#{normalized_email}"]
      ))
      return unless recovery_allowed_for_email?(normalized_email)

      candidates, truncated = find_recoverable_orders(email: normalized_email, reference: normalized_reference)
      return if candidates.empty?

      event_ids = candidates.map(&:event_id).uniq.sort
      Event.where(id: event_ids).order(:id).lock("FOR KEY SHARE").select(:id).to_a

      locked_by_id = Order.where(id: candidates.map(&:id))
        .order(:id)
        .lock
        .preload(:event)
        .each_with_object({}) do |order, acc|
          acc[order.id] = order if recoverable_order?(order, email: normalized_email, reference: normalized_reference)
        end

      ordered = candidates.filter_map { |candidate| locked_by_id[candidate.id] }
      return if ordered.empty?

      ordered.sort_by(&:id).each do |order|
        # Knowing an email (or reference + email) must not revoke the buyer's existing
        # links. Rotate only to restore access after an explicit revocation.
        GuestOrderAccess.issue!(order, rotate: order.guest_access_revoked_at.present?)
      end

      if ordered.size == 1 && !truncated
        EmailService.send_order_recovery_async(ordered.first)
      else
        EmailService.send_order_recovery_async(ordered, truncated: truncated)
      end
    end
  end

  private

  def find_recoverable_orders(email:, reference:)
    scope = Order.where(user_id: nil).where("LOWER(BTRIM(buyer_email)) = ?", email)
    if reference.present?
      [scope.where(reference: reference).limit(1).to_a, false]
    else
      rows = scope.where.not(status: :expired)
        .order(created_at: :desc, id: :desc)
        .limit(MAX_RECOVERY_ORDERS + 1)
        .to_a
      truncated = rows.size > MAX_RECOVERY_ORDERS
      [truncated ? rows.first(MAX_RECOVERY_ORDERS) : rows, truncated]
    end
  end

  def recoverable_order?(order, email:, reference:)
    return false unless order.user_id.nil?
    return false unless order.buyer_email.to_s.strip.downcase == email
    return order.reference == reference if reference.present?

    !order.expired?
  end

  def recovery_allowed_for_email?(email)
    !MessageDelivery.where(template: "order_recovery")
      .where.not(status: :failed)
      .where("LOWER(recipient) = ?", email)
      .where(created_at: RECOVERY_COOLDOWN.ago..)
      .exists?
  end
end

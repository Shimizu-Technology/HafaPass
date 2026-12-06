# frozen_string_literal: true

require "digest"

class OrderRecoveryRequestJob < ApplicationJob
  queue_as :emails
  self.log_arguments = false

  RECOVERY_COOLDOWN = 2.minutes
  MAX_RECOVERY_ORDERS = 100

  retry_on ActiveRecord::Deadlocked, ActiveRecord::SerializationFailure, wait: :polynomially_longer, attempts: 5

  def perform(email:, reference: nil, request_id: nil)
    normalized_email = email.to_s.strip.downcase
    normalized_reference = reference.to_s.strip.upcase.presence
    return if normalized_email.blank? || MessageDelivery.placeholder_email?(normalized_email)

    idempotency_key = delivery_idempotency_key(request_id)
    delivery_id_to_reenqueue = nil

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
      if (existing = MessageDelivery.find_by(idempotency_key: idempotency_key))
        # If the initial post-commit MessageDeliveryJob enqueue failed, a replay
        # must not strand the committed queued (or retryable failed) delivery.
        if !existing.provider_replay_expired? &&
            RuntimeRecoveryJob.recoverable_deliveries(MessageDelivery.where(id: existing.id)).exists?
          delivery_id_to_reenqueue = existing.id
        end
        next
      end
      next unless recovery_allowed_for_email?(normalized_email)

      candidates, truncated = find_recoverable_orders(email: normalized_email, reference: normalized_reference)
      next if candidates.empty?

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
      next if ordered.empty?

      ordered.sort_by(&:id).each do |order|
        # Knowing an email (or reference + email) must not revoke the buyer's existing
        # links. Rotate only to restore access after an explicit revocation.
        GuestOrderAccess.issue!(order, rotate: order.guest_access_revoked_at.present?)
      end

      if ordered.size == 1 && !truncated
        EmailService.send_order_recovery_async(ordered.first, idempotency_key: idempotency_key)
      else
        EmailService.send_order_recovery_async(ordered, truncated: truncated, idempotency_key: idempotency_key)
      end
    end

    if delivery_id_to_reenqueue
      RuntimeRecoveryJob.enqueue_unless_pending(MessageDeliveryJob, delivery_id_to_reenqueue)
    end
  end

  private

  def delivery_idempotency_key(request_id)
    stable_id = request_id.to_s.strip.presence || job_id.to_s
    key_part = stable_id.length <= 128 ? stable_id : Digest::SHA256.hexdigest(stable_id)
    "order-recovery/#{key_part}"
  end

  def find_recoverable_orders(email:, reference:)
    scope = Order.where(user_id: nil)
      .where("LOWER(BTRIM(buyer_email)) = ?", email)
      .left_outer_joins(:roster_participant_ticket)
      .where(
        "COALESCE(orders.source, '') NOT IN (?) OR (roster_participant_tickets.confirmation_state = ? AND roster_participant_tickets.status = ?)",
        Order::ROSTER_SOURCES,
        "released",
        "active"
      )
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
    return false if order.roster_generic_recovery_blocked?
    return false unless order.buyer_email.to_s.strip.downcase == email
    return order.reference == reference if reference.present?

    !order.expired?
  end

  def recovery_allowed_for_email?(email, now: Time.current)
    deliveries = MessageDelivery.where(template: "order_recovery")
      .where("LOWER(recipient) = ?", email)

    return false if deliveries.where(created_at: (now - RECOVERY_COOLDOWN)..)
      .where.not(status: :failed)
      .exists?

    # A delivery whose provider outcome is unknown (or actively leased) may still
    # have been accepted or be retried under its original idempotency key, so it
    # must stay active for the cooldown and never trigger a fresh delivery with a
    # second idempotency key while retryable.
    return false if deliveries.where("send_lease_expires_at > ?", now).exists?

    return false if deliveries.unconfirmed_provider_result
      .where(status: [:queued, :failed])
      .where("COALESCE(provider_attempted_at, created_at) > ?", now - MessageDelivery::PROVIDER_REPLAY_WINDOW)
      .exists?

    return false if deliveries.where(created_at: (now - RECOVERY_COOLDOWN)..)
      .unconfirmed_provider_result
      .exists?

    true
  end
end

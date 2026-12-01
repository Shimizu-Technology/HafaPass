# frozen_string_literal: true

class ExpireSeatHoldsJob < ApplicationJob
  queue_as :default

  # A session claimed by a pending order is left to ExpireInventoryHoldsJob,
  # which expires the order (and releases its seats) once the order is due,
  # within its time budget and with parallel Stripe calls. Expiring it here
  # would make serial, unbudgeted Stripe calls on the same queue during an
  # outage. expire! did nothing for an order that wasn't due yet anyway.
  def perform(at = Time.current)
    SeatHoldSession.where(status: [:active, :claimed]).where(expires_at: ..at).find_each do |session|
      if session.status_claimed?
        release_claimed(session, at)
      else
        Seating::SessionLifecycle.release!(session, reason: "seat_hold_expired", expired: true, at: at)
      end
    rescue StandardError => e
      Sentry.capture_exception(e)
      Rails.logger.error({ event: "seat_hold_expiry_failed", seat_hold_session_id: session.id,
        error_class: e.class.name }.to_json)
    end
  end

  private

  # A claimed session should end with its order: consumed when it completes,
  # released when it expires or is cancelled. One left claimed by an order
  # that is gone, cancelled or expired holds its seats for nobody, so it is
  # released. One still claimed by any other finished order (a completed sale
  # that never consumed it) is left alone and logged: releasing it could
  # resell a sold seat.
  def release_claimed(session, at)
    order = session.order
    return if order&.pending?

    if order.nil? || order.cancelled? || order.expired?
      Seating::SessionLifecycle.release!(session, reason: "seat_hold_expired", expired: true, at: at, allow_claimed: true)
    else
      Rails.logger.warn({ event: "seat_hold_claimed_by_finished_order", seat_hold_session_id: session.id,
        order_id: order.id, order_status: order.status }.to_json)
    end
  end
end

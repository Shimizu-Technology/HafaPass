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
  # that is gone or finished holds its seats for nobody, and its blocking
  # hold rows would stop the seat from ever being held again (the unique
  # index on blocking holds), so it is released. That can't resell a sold
  # seat: Seating::HoldAllocator refuses any seat with an issued, checked-in
  # or transferred ticket, whatever its holds say.
  def release_claimed(session, at)
    order = session.order
    return if order&.pending?

    unless order.nil? || order.cancelled? || order.expired?
      Rails.logger.warn({ event: "seat_hold_claimed_by_finished_order", seat_hold_session_id: session.id,
        order_id: order.id, order_status: order.status }.to_json)
    end
    Seating::SessionLifecycle.release!(session, reason: "seat_hold_expired", expired: true, at: at, allow_claimed: true)
  end
end

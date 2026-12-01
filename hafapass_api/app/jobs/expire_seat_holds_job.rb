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
      next if session.status_claimed? && session.order&.pending?

      Seating::SessionLifecycle.release!(session, reason: "seat_hold_expired", expired: true, at: at)
    rescue StandardError => e
      Sentry.capture_exception(e)
      Rails.logger.error({ event: "seat_hold_expiry_failed", seat_hold_session_id: session.id,
        error_class: e.class.name }.to_json)
    end
  end
end

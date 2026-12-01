# frozen_string_literal: true

class EventCancellationRefundItem < ApplicationRecord
  belongs_to :event_cancellation_refund_run
  belongs_to :order
  enum :status, { pending: 0, refunded: 1, failed: 2, needs_manual: 3, skipped: 4,
    waiting_on_pending_refund: 5, waiting_on_dispute: 6 }
  # order: the order's own balance on its cancelled event. pass_night: a pass
  # order's pro-rated share for one cancelled included night
  # (Passes::NightRefunds); pass_ticket_shares holds each pass ticket's share.
  enum :kind, { order: 0, pass_night: 1 }, prefix: true

  def refund_key
    "event-cancellation/#{event_cancellation_refund_run.event_id}/#{order_id}/#{retry_generation}"
  end

  # Every key this item has used, across retry generations.
  def refund_key_prefix
    "event-cancellation/#{event_cancellation_refund_run.event_id}/#{order_id}/"
  end
end

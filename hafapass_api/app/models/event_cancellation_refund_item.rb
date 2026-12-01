# frozen_string_literal: true

class EventCancellationRefundItem < ApplicationRecord
  # An order item belongs to its run through event_cancellation_refund_run_id
  # (run.items). A pass-night item uses pass_night_run_id instead, so the
  # previous release's job, which reaches items only through run.items, never
  # processes a pass share during a rolling deploy.
  belongs_to :event_cancellation_refund_run, optional: true
  belongs_to :pass_night_run, class_name: "EventCancellationRefundRun", optional: true
  belongs_to :order
  enum :status, { pending: 0, refunded: 1, failed: 2, needs_manual: 3, skipped: 4,
    waiting_on_pending_refund: 5, waiting_on_dispute: 6 }
  # order: the order's own balance on its cancelled event. pass_night: a pass
  # order's pro-rated share for one cancelled included night
  # (Passes::NightRefunds); pass_ticket_shares holds each pass ticket's share.
  enum :kind, { order: 0, pass_night: 1 }, prefix: true

  scope :for_run, ->(run_id) { where(event_cancellation_refund_run_id: run_id).or(where(pass_night_run_id: run_id)) }

  # Every run with an item for this order: its own event's and, for a pass
  # order, each cancelled included night's.
  def self.run_ids_for_order(order_id)
    where(order_id: order_id).pluck(:event_cancellation_refund_run_id, :pass_night_run_id).flatten.compact.uniq.sort
  end

  def self.resume_runs_for_order!(order_id)
    run_ids_for_order(order_id).each { |run_id| EventCancellationRefundJob.perform_later(run_id) }
  end

  def run
    event_cancellation_refund_run || pass_night_run
  end

  def run_id
    event_cancellation_refund_run_id || pass_night_run_id
  end

  def refund_key
    "event-cancellation/#{run.event_id}/#{order_id}/#{retry_generation}"
  end

  # Every key this item has used, across retry generations.
  def refund_key_prefix
    "event-cancellation/#{run.event_id}/#{order_id}/"
  end
end

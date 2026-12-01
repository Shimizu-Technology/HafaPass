# frozen_string_literal: true

class CheckoutWaitingRoom < ApplicationRecord
  DEFAULT_RATE = 3
  RATE_RANGE = (1..30).freeze

  belongs_to :event
  has_many :entries, class_name: "CheckoutWaitingRoomEntry", inverse_of: :checkout_waiting_room

  validates :admissions_per_second, numericality: { only_integer: true, in: RATE_RANGE }

  def current_entries
    entries.where(generation: generation)
  end

  def summary(at: Time.current)
    counts = current_entries.left_joins(:order).pick(
      Arel.sql("COUNT(*) FILTER (WHERE admitted_at IS NULL AND retired_at IS NULL AND COALESCE(checkout_waiting_room_entries.last_seen_at, checkout_waiting_room_entries.created_at) > ?)",
        at - CheckoutWaitingRooms::Queue::PRESENCE_TTL),
      Arel.sql("COUNT(*) FILTER (WHERE checkout_waiting_room_entries.expires_at > ? AND retired_at IS NULL AND orders.completed_at IS NULL AND (consumed_at IS NULL OR (orders.status = ? AND orders.expires_at > ?)))",
        at, Order.statuses.fetch("pending"), at),
      Arel.sql("COUNT(*) FILTER (WHERE orders.completed_at IS NOT NULL)")
    )
    { waiting: counts[0], admitted: counts[1], completed: counts[2] }
  end
end

# frozen_string_literal: true

class RetireStaleWaitingRoomEntriesJob < ApplicationJob
  queue_as :default

  def perform(at = Time.current)
    CheckoutWaitingRoom.joins(:event)
      .where(events: { checkout_waiting_room_enabled: true })
      .find_each do |room|
        CheckoutWaitingRooms::Queue.sweep_stale_entries!(room, at: at)
      rescue StandardError => e
        Sentry.capture_exception(e)
        Rails.logger.error({ event: "waiting_room_stale_retire_failed",
          checkout_waiting_room_id: room.id, error_class: e.class.name }.to_json)
      end
  end
end

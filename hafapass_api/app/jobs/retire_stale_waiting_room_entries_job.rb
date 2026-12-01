# frozen_string_literal: true

class RetireStaleWaitingRoomEntriesJob < ApplicationJob
  queue_as :default
  limits_concurrency to: 1, key: ->(*_args) { "all" }, duration: 5.minutes, group: name

  def perform(at = Time.current)
    CheckoutWaitingRoom.joins(:event)
      .includes(:event)
      .where(events: { checkout_waiting_room_enabled: true })
      .where.not(events: { status: Event.statuses.values_at(:cancelled, :completed, :archived) })
      .find_each do |room|
        next if event_ended?(room.event, at: at)

        CheckoutWaitingRooms::Queue.sweep_stale_entries!(room, at: at)
      rescue StandardError => e
        Sentry.capture_exception(e)
        Rails.logger.error({ event: "waiting_room_stale_retire_failed",
          checkout_waiting_room_id: room.id, error_class: e.class.name }.to_json)
      end
  end

  private

  def event_ended?(event, at:)
    end_anchor = event.effective_ends_at
    end_anchor.present? && end_anchor <= at
  end
end

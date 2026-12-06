# frozen_string_literal: true

class Api::V1::Admin::CheckoutWaitingRoomsController < Api::V1::Admin::BaseController
  before_action :load_event

  def show
    render json: configuration
  end

  def update
    enabled = params[:enabled]
    rate = Integer(params[:admissions_per_second].to_s, 10, exception: false)
    unless [true, false].include?(enabled) && CheckoutWaitingRoom::RATE_RANGE.cover?(rate)
      return render json: { code: "invalid_waiting_room_configuration" }, status: :unprocessable_content
    end

    Event.transaction do
      @event.organization.lock!("FOR KEY SHARE")
      @event.lock!("FOR NO KEY UPDATE")
      if enabled && @event.live_money_proof_candidate?
        return render json: { code: "invalid_waiting_room_configuration" }, status: :unprocessable_content
      end

      room = CheckoutWaitingRoom.find_or_create_by!(event: @event)
      room.lock!("FOR NO KEY UPDATE")
      before = { enabled: @event.checkout_waiting_room_enabled?, admissions_per_second: room.admissions_per_second }
      after = { enabled: enabled, admissions_per_second: rate }
      toggled = before[:enabled] != enabled
      if toggled
        EventSeatingConfiguration.lock_for_events!(@event.id)
        # Disable/re-enable cannot revive an old position or admission token.
        if enabled
          room.generation += 1
          room.enabled_at = Time.current
          room.head_entry_id = CheckoutWaitingRoomEntry.connection.select_value(
            "SELECT pg_sequence_last_value(pg_get_serial_sequence('checkout_waiting_room_entries', 'id'))"
          )
        end
        room.next_admission_at = nil
        room.sales_open_at = nil
        room.position_frontier_id = nil
        room.position_frontiers = {}
        @event.update!(checkout_waiting_room_enabled: enabled)
        PublicEventCache.bump_after_commit!
      end
      room.update!(admissions_per_second: rate)
      if before != after
        AuditLogger.record!(action: "event.checkout_waiting_room_updated", auditable: @event, event: @event,
          organization: @event.organization, actor: current_user, request: request,
          before_data: before, after_data: after)
      end
    end
    render json: configuration
  end

  private

  def load_event
    response.headers["Cache-Control"] = "private, no-store"
    @event = Event.find(params[:event_id])
  end

  def configuration
    room = CheckoutWaitingRoom.find_by(event: @event)
    enabled = @event.checkout_waiting_room_enabled?
    counts = room && enabled ? room.summary : { waiting: 0, admitted: 0, completed: 0 }
    { enabled: enabled, admissions_per_second: room&.admissions_per_second || CheckoutWaitingRoom::DEFAULT_RATE }.merge(counts)
  end
end

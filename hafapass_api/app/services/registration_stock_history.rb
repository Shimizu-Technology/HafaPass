# frozen_string_literal: true

# New writers call stamp! inside their inventory transaction, with the event
# and types already locked. The stamps are independent of the sale artifacts.
class RegistrationStockHistory
  PROOF_ACTION = "registration.stock_history_verified_unused"
  EVENT_STOCK_ACTIONS = %w[order.completed order.expired order.cancelled inventory_allocation.created
    seat_hold.created box_office.offline_pack_issued].freeze

  class << self
    def stamp!(events:, types: [], at: Time.current)
      stamp_rows(Event, events, at)
      stamp_rows(TicketType, types, at)
    end

    def historical_reservation_at(record)
      return record.first_stock_reserved_at if record.first_stock_reserved_at

      if record.is_a?(Event)
        event_history_at(record)
      else
        type_history_at(record)
      end
    end

    def verified_unused?(record, cutoff:)
      return true if record.new_record? || record.created_at >= cutoff

      AuditLog.where(action: PROOF_ACTION, auditable: record, outcome: "succeeded")
        .where("occurred_at >= ?", cutoff).exists?
    end

    def record_unused!(event_id:, ticket_type_id: nil, evidence:)
      unless evidence.match?(/\A[A-Za-z0-9._\/-]{1,120}\z/)
        raise ArgumentError, "Supply a reference to the reviewed zero-reservation evidence"
      end
      cutoff = RegistrationClassification.drained_at
      raise ArgumentError, "Outgoing inventory writers must be drained first" unless cutoff

      Event.transaction do
        event = Event.lock("FOR NO KEY UPDATE").find(event_id)
        record = ticket_type_id ? event.ticket_types.lock.find(ticket_type_id) : event
        raise ArgumentError, "Stock history already exists" if historical_reservation_at(record)

        AuditLogger.record!(action: PROOF_ACTION, auditable: record, event: event,
          metadata: { evidence_reference: evidence }, deduplication_key: "#{record.class.name}/#{record.id}/#{cutoff.iso8601(6)}")
      end
    end

    def backfill!(after_event_id: 0, limit: 100)
      Event.where("id > ?", after_event_id).order(:id).limit(limit).pluck(:id).each do |id|
        Event.transaction do
          event = Event.lock("FOR NO KEY UPDATE").find_by(id: id)
          next unless event

          type_times = event.ticket_types.order(:id).lock.filter_map do |type|
            at = historical_reservation_at(type)
            stamp!(events: [], types: [type], at: at) if at
            at
          end
          first = [historical_reservation_at(event), *type_times].compact.min
          stamp!(events: [event], at: first) if first
          RegistrationClassification.assign_external_id!(event) if event.registration_event?
        end
        yield id if block_given?
      end
    end

    private

    def stamp_rows(model, rows, at)
      ids = rows.reject(&:first_stock_reserved_at).map(&:id).uniq
      return if ids.empty?

      model.where(id: ids, first_stock_reserved_at: nil).update_all(first_stock_reserved_at: at)
    end

    def event_history_at(event)
      times = [
        event.ticket_types.minimum(:first_stock_reserved_at),
        event.ticket_types.where("quantity_sold > 0").minimum(:updated_at),
        OrderItem.joins(:order).where(orders: { event_id: event.id }).minimum("order_items.created_at"),
        InventoryHold.where(event_id: event.id).minimum(:created_at),
        WaitlistOffer.where(event_id: event.id).minimum(:created_at),
        OfflineCashPack.where(event_id: event.id).minimum(:created_at),
        Ticket.where(event_id: event.id).minimum(:created_at),
        SeatHold.where(event_seat_id: event.event_seats.select(:id)).minimum(:created_at),
        event.inventory_allocations.minimum(:created_at),
        AuditLog.where(event_id: event.id, action: EVENT_STOCK_ACTIONS, outcome: "succeeded").minimum(:occurred_at)
      ]
      times << pass_history_at(event)
      times.compact.min
    end

    def pass_history_at(event)
      types = event.pass_inclusions.select(:ticket_type_id)
      [
        Ticket.where(ticket_type_id: types).minimum(:created_at),
        OrderItem.where(ticket_type_id: types).minimum(:created_at),
        InventoryHold.where(ticket_type_id: types).minimum(:created_at),
        WaitlistOffer.where(ticket_type_id: types).minimum(:created_at),
        InventoryAllocation.where(ticket_type_id: types).minimum(:created_at)
      ].compact.min
    end

    def type_history_at(type)
      pack_line = [{ ticket_type_id: type.id }].to_json
      [
        (type.updated_at if type.quantity_sold.positive?),
        type.tickets.minimum(:created_at),
        type.order_items.minimum(:created_at),
        type.inventory_holds.minimum(:created_at),
        type.waitlist_offers.minimum(:created_at),
        type.inventory_allocations.minimum(:created_at),
        type.seat_holds.minimum(:created_at),
        OfflineCashPack.where(event_id: type.event_id).where("lines @> ?::jsonb", pack_line).minimum(:created_at),
        AuditLog.where(event_id: type.event_id, action: "inventory_allocation.created", outcome: "succeeded")
          .where("after_data->>'ticket_type_id' = ?", type.id.to_s).minimum(:occurred_at)
      ].compact.min
    end
  end
end

# frozen_string_literal: true

# New writers call stamp! inside their inventory transaction, with the event
# and types already locked. The stamps are independent of the sale artifacts.
class RegistrationStockHistory
  PROOF_ACTION = "registration.stock_history_verified_unused"

  class << self
    def stamp!(events:, types: [], at: Time.current)
      event_ids = unstamped_ids(events)
      type_ids = unstamped_ids(types)
      if event_ids.any? && type_ids.any?
        # Both row sets are already locked. Commit their markers in one round trip.
        sql = Event.sanitize_sql_array([<<~SQL, { event_ids: event_ids, type_ids: type_ids, at: at }])
          WITH stamped_events AS (
            UPDATE events SET first_stock_reserved_at = :at
            WHERE id IN (:event_ids) AND first_stock_reserved_at IS NULL
          )
          UPDATE ticket_types SET first_stock_reserved_at = :at
          WHERE id IN (:type_ids) AND first_stock_reserved_at IS NULL
        SQL
        Event.connection.execute(sql, "Stamp registration inventory")
      elsif event_ids.any?
        stamp_rows(Event, event_ids, at)
      elsif type_ids.any?
        stamp_rows(TicketType, type_ids, at)
      end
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
      return false unless cutoff
      return true if record.new_record? || record.created_at >= cutoff

      AuditLog.where(action: PROOF_ACTION, auditable: record, event_id: stock_event_id(record),
        outcome: "succeeded", deduplication_key: proof_key(record, cutoff))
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
        EventSeatingConfiguration.lock_for_events!(event.id) unless ticket_type_id
        record = ticket_type_id ? event.ticket_types.lock.find(ticket_type_id) : event
        raise ArgumentError, "Stock history already exists" if historical_reservation_at(record)

        AuditLogger.record!(action: PROOF_ACTION, auditable: record, event: event,
          metadata: { evidence_reference: evidence }, deduplication_key: proof_key(record, cutoff))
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
          RegistrationClassification.assign_external_id!(event) if RegistrationClassification.backfill_identity?(event)
        end
        yield id if block_given?
      end
    end

    private

    def stock_event_id(record)
      record.is_a?(Event) ? record.id : record.event_id
    end

    def proof_key(record, cutoff)
      "#{record.class.name}/#{record.id}/#{stock_event_id(record)}/#{cutoff.getutc.iso8601(6)}"
    end

    def unstamped_ids(rows)
      rows.reject(&:first_stock_reserved_at).map(&:id).uniq
    end

    def stamp_rows(model, ids, at)
      model.where(id: ids, first_stock_reserved_at: nil).update_all(first_stock_reserved_at: at)
    end

    def event_history_at(event)
      times = [
        event.ticket_types.minimum(:first_stock_reserved_at),
        event.ticket_types.where("quantity_sold > 0").minimum(:updated_at),
        OrderItem.item_ticket.joins(:order).where(orders: { event_id: event.id }).minimum("order_items.created_at"),
        InventoryHold.where(event_id: event.id).minimum(:created_at),
        catalog_history_at(event),
        WaitlistOffer.where(event_id: event.id).minimum(:created_at),
        OfflineCashPack.where(event_id: event.id).minimum(:created_at),
        Ticket.where(event_id: event.id).minimum(:created_at),
        SeatHold.where(event_seat_id: event.event_seats.select(:id)).minimum(:created_at),
        seat_hold_history(event.id).minimum(:occurred_at),
        event.inventory_allocations.minimum(:created_at),
        inventory_audits(event.id).minimum(:occurred_at),
        AuditLog.where(event_id: event.id, outcome: "succeeded",
          action: %w[box_office.offline_pack_issued box_office.offline_cash_synced box_office.cash_sale_created]).minimum(:occurred_at)
      ]
      times << pass_history_at(event)
      times.compact.min
    end

    def pass_history_at(event)
      links = event.pass_inclusions
      return unless links.exists?

      type_ids = links.select(:ticket_type_id)
      types = TicketType.where(id: type_ids)
      audited_types = types.where("ticket_types.event_id = audit_logs.event_id")
        .where("ticket_types.id::text = audit_logs.after_data->>'ticket_type_id'")
      [
        types.minimum(:first_stock_reserved_at),
        types.where("quantity_sold > 0").minimum(:updated_at),
        Ticket.where(ticket_type_id: type_ids).minimum(:created_at),
        OrderItem.item_ticket.where(ticket_type_id: type_ids).minimum(:created_at),
        InventoryHold.where(ticket_type_id: type_ids).minimum(:created_at),
        WaitlistOffer.where(ticket_type_id: type_ids).minimum(:created_at),
        InventoryAllocation.where(ticket_type_id: type_ids).minimum(:created_at),
        inventory_audits(types.select(:event_id)).where(audited_types.select(:id).arel.exists).minimum(:occurred_at)
      ].compact.min
    end

    def type_history_at(type)
      pack_line = [{ ticket_type_id: type.id }].to_json
      [
        (type.updated_at if type.quantity_sold.positive?),
        type.tickets.minimum(:created_at),
        type.order_items.item_ticket.minimum(:created_at),
        type.inventory_holds.minimum(:created_at),
        type.waitlist_offers.minimum(:created_at),
        type.inventory_allocations.minimum(:created_at),
        type.seat_holds.minimum(:created_at),
        seat_hold_history(type.event_id).where(<<~SQL, type.id).minimum(:occurred_at),
          EXISTS (
            SELECT 1 FROM event_seats
            WHERE event_seats.ticket_type_id = ?
              AND (event_seats.id = seat_audit_events.event_seat_id OR
                (seat_audit_events.metadata -> 'event_seat_ids') @> jsonb_build_array(event_seats.id))
          )
        SQL
        OfflineCashPack.where(event_id: type.event_id).where("lines @> ?::jsonb", pack_line).minimum(:created_at),
        inventory_audits(type.event_id).where("after_data->>'ticket_type_id' = ?", type.id.to_s).minimum(:occurred_at)
      ].compact.min
    end

    def seat_hold_history(event_id)
      SeatAuditEvent.where(event_id: event_id, action: "seat_hold.created")
    end

    def inventory_audits(event_id)
      scope = AuditLog.where(event_id: event_id, outcome: "succeeded")
      scope.where(action: "inventory_allocation.created").or(
        # Creation snapshots can omit the initial database default, offered.
        scope.where(action: "waitlist_offer.created", auditable_type: "WaitlistOffer")
          .where("COALESCE(after_data->>'status', 'offered') = 'offered'")
      )
    end

    def catalog_history_at(event)
      # Checkout also writes holds for unlimited donations and extras. Look
      # through later audited edits to recover the inventory limit at the hold.
      CatalogItemHold.joins(:catalog_item, :order).where(orders: { event_id: event.id })
        .where(<<~SQL).minimum("catalog_item_holds.created_at")
          COALESCE((
            SELECT audit_logs.before_data->>'inventory_quantity' IS NOT NULL
            FROM audit_logs
            WHERE audit_logs.auditable_type = 'CatalogItem'
              AND audit_logs.auditable_id = catalog_items.id
              AND audit_logs.action = 'catalog_item.updated'
              AND audit_logs.outcome = 'succeeded'
              AND audit_logs.occurred_at >= catalog_item_holds.created_at
              AND jsonb_exists(audit_logs.after_data, 'inventory_quantity')
            ORDER BY audit_logs.occurred_at, audit_logs.id
            LIMIT 1
          ), catalog_items.inventory_quantity IS NOT NULL)
        SQL
    end
  end
end

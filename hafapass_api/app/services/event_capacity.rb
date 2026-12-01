# frozen_string_literal: true

class EventCapacity
  class << self
    def committed_for(event, at: Time.current)
      direct_sold(event) +
        direct_holds(event, at: at) +
        direct_waitlist_offers(event, at: at) +
        direct_seat_holds(event, at: at) +
        pass_child_tickets(event) +
        pass_holds_targeting(event, at: at)
    end

    def remaining_for(event, at: Time.current)
      return Float::INFINITY if event.max_capacity.blank?

      [event.max_capacity - committed_for(event, at: at), 0].max
    end

    def remaining_for_events(events, at: Time.current)
      bounded = bounded_events(events)
      committed = committed_for_events(bounded, at: at)
      bounded.to_h { |ev| [ev.id, [ev.max_capacity - committed.fetch(ev.id), 0].max] }
    end

    # Unclamped committed_for for each persisted event with a max_capacity, in
    # one statement (the same rows committed_for sums).
    def committed_for_events(events, at: Time.current)
      bounded = bounded_events(events)
      return {} if bounded.empty?

      ids = bounded.map(&:id)
      counts = Event.connection.select_rows(<<~SQL, "Event capacity")
        SELECT event_id, SUM(quantity) FROM (
          #{TicketType.where(event_id: ids).group(:event_id).select(:event_id, "SUM(quantity_sold) AS quantity").to_sql}
          UNION ALL
          #{InventoryHold.active.where(event_id: ids).where("expires_at > ?", at).group(:event_id).select(:event_id, "SUM(quantity) AS quantity").to_sql}
          UNION ALL
          #{WaitlistOffer.holding_inventory(at).where(event_id: ids).group(:event_id).select(:event_id, "SUM(quantity) AS quantity").to_sql}
          UNION ALL
          #{direct_seat_holds_for(ids, at: at).group("event_seating_configurations.event_id").select("event_seating_configurations.event_id", "COUNT(*) AS quantity").to_sql}
          UNION ALL
          #{pass_child_tickets_for(ids).group(:event_id).select(:event_id, "COUNT(*) AS quantity").to_sql}
          UNION ALL
          #{pass_holds_for(ids, at: at).group("ticket_type_included_events.included_event_id").select("ticket_type_included_events.included_event_id AS event_id", "SUM(inventory_holds.quantity) AS quantity").to_sql}
        ) AS commitments
        GROUP BY event_id
      SQL
      totals = counts.to_h
      ids.index_with { |id| totals.fetch(id, 0).to_i }
    end

    def bounded_events(events)
      Array(events).compact.uniq(&:id).select { |ev| ev.persisted? && ev.max_capacity.present? }
    end

    def pass_committed_for(event, at: Time.current)
      return 0 unless event.persisted?
      return 0 if event.pass_inclusions.loaded? && event.pass_inclusions.empty?

      pass_child_tickets(event) + pass_holds_targeting(event, at: at)
    end

    def pass_committed_by_event_ids(event_ids, at: Time.current, child_counts: nil)
      ids = Array(event_ids).compact.uniq
      return {} if ids.empty?

      child_counts ||= pass_child_tickets_for(ids).group(:event_id).count
      hold_counts = pass_holds_for(ids, at: at).group("ticket_type_included_events.included_event_id").sum(:quantity)

      ids.index_with { |id| child_counts.fetch(id, 0) + hold_counts.fetch(id, 0) }
    end

    def direct_sold(event)
      event.persisted? ? event.ticket_types.sum(:quantity_sold) : event.ticket_types.sum(&:quantity_sold)
    end

    def direct_holds(event, at: Time.current)
      return 0 unless event.persisted?

      event.inventory_holds.active.where("inventory_holds.expires_at > ?", at).sum(:quantity)
    end

    def direct_waitlist_offers(event, at: Time.current)
      return 0 unless event.persisted?

      event.waitlist_offers.holding_inventory(at).sum(:quantity)
    end

    def direct_seat_holds(event, at: Time.current)
      return 0 unless event.persisted? && event.event_seating_configuration

      direct_seat_holds_for(event.id, at: at).count
    end

    def pass_child_tickets(event)
      return 0 unless event.persisted?

      pass_child_tickets_for(event.id).count
    end

    def pass_holds_targeting(event, at: Time.current)
      return 0 unless event.persisted?

      pass_holds_for(event.id, at: at).sum(:quantity)
    end

    private

    def direct_seat_holds_for(ids, at:)
      SeatHold.status_active
        .joins(:seat_hold_session, event_seat: :event_seating_configuration)
        .where(event_seating_configurations: { event_id: ids })
        .where(seat_hold_sessions: { status: SeatHoldSession.statuses[:active] })
        .where("seat_hold_sessions.expires_at > ?", at)
    end

    def pass_child_tickets_for(ids)
      Ticket.where(event_id: ids).where.not(parent_ticket_id: nil).where.not(status: :cancelled)
    end

    def pass_holds_for(ids, at:)
      InventoryHold.active
        .where("inventory_holds.expires_at > ?", at)
        .joins("INNER JOIN ticket_type_included_events ON ticket_type_included_events.ticket_type_id = inventory_holds.ticket_type_id")
        .where(ticket_type_included_events: { included_event_id: ids })
    end
  end
end

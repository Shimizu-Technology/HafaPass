# frozen_string_literal: true

module Seating
  class ConfigurationActivator
    class ConfigurationError < StandardError; end

    def self.call(**)
      new(**).call
    end

    def initialize(event:, venue_layout:, zone_ticket_types:, actor:)
      @event = event
      @venue_layout = venue_layout
      @zone_ticket_types = zone_ticket_types.to_h.transform_keys(&:to_i).transform_values(&:to_i)
      @actor = actor
    end

    def call
      EventSeatingConfiguration.transaction do
        event.lock!("FOR NO KEY UPDATE")
        validate_configuration!
        layout_zone_ids = venue_layout.seating_price_zones.pluck(:id).sort
        unless zone_ticket_types.keys.sort == layout_zone_ids
          raise ConfigurationError, "Map every layout price zone to a ticket type"
        end
        zones = venue_layout.seating_price_zones.where(id: layout_zone_ids).index_by(&:id)

        mapped_type_ids = zone_ticket_types.values.uniq
        ticket_types = event.ticket_types.where(id: mapped_type_ids).order(:id).lock.index_by(&:id)
        raise ConfigurationError, "Every mapped ticket type must belong to this event" unless ticket_types.length == mapped_type_ids.length
        if ticket_types.values.any?(&:registration_kind?)
          raise ConfigurationError, "Assigned seating cannot be activated for team-entry products"
        end

        existing = EventSeatingConfiguration.lock_for_events!(event.id).first
        if existing
          if replacement_history?(existing)
            raise ConfigurationError, "A seating configuration with sales or operational history cannot be replaced"
          end
          existing.event_seats.destroy_all
          existing.destroy!
        end

        configuration = event.create_event_seating_configuration!(venue_layout: venue_layout, status: :draft)
        zone_ticket_types.each do |zone_id, ticket_type_id|
          configuration.event_price_zones.create!(seating_price_zone: zones.fetch(zone_id), ticket_type: ticket_types.fetch(ticket_type_id))
        end
        create_event_seats!(configuration)
        synchronize_inventory!(configuration, ticket_types)
        configuration.update!(status: :active, activated_at: Time.current)
        Audit.record!(event: event, action: "seating.configuration_activated", actor: actor,
          metadata: { venue_layout_id: venue_layout.id, event_seat_count: configuration.event_seats.count })
        configuration
      end
    rescue ActiveRecord::RecordInvalid => e
      raise ConfigurationError, e.record.errors.full_messages.to_sentence
    end

    private

    attr_reader :event, :venue_layout, :zone_ticket_types, :actor

    def validate_configuration!
      raise ConfigurationError, "Publish the venue layout before activating it" unless venue_layout.status_published?
      unless event.venue_id == venue_layout.venue_id && event.organization_id == venue_layout.organization_id
        raise ConfigurationError, "The layout must belong to this event's venue and organization"
      end
      raise ConfigurationError, "A venue layout needs at least one active seat" unless venue_layout.venue_seats.where(active: true).exists?
      if event.ticket_types.where(is_pass: true).exists? ||
          TicketTypeIncludedEvent.where(ticket_type_id: event.ticket_types.select(:id)).exists?
        raise ConfigurationError, "Assigned seating cannot be activated on an event with multi-night pass ticket types"
      end
      if TicketTypeIncludedEvent.where(included_event_id: event.id).exists?
        raise ConfigurationError, "Assigned seating cannot be activated on an event included in a multi-night pass"
      end

      if event.inventory_allocations.where("quantity > issued_quantity + released_quantity").exists?
        raise ConfigurationError, "Release remaining general admission holds before activating assigned seating"
      end

      validate_companion_pairs!
    end

    # Pairing rule (shared with Seating::HoldAllocator): a wheelchair space and
    # its companion seats carry the same companion_group within one layout.
    # Holds can only enforce an existing pair, so every active wheelchair space
    # must already have at least one active companion seat in its group.
    def validate_companion_pairs!
      seats = venue_layout.venue_seats.where(active: true)
      # Rows saved before VenueSeat normalized companion_group may still hold
      # whitespace-only values; those never count as a group.
      companion_groups = seats.accessibility_kind_companion.where("BTRIM(venue_seats.companion_group) <> ''").select(:companion_group)
      unpaired = seats.accessibility_kind_wheelchair
        .where("venue_seats.companion_group IS NULL OR BTRIM(venue_seats.companion_group) = '' OR venue_seats.companion_group NOT IN (?)",
          companion_groups)
      count = unpaired.count
      return if count.zero?

      # Count in SQL; load only the seats named in the message.
      labels = unpaired.includes(seating_row: :seating_section).reorder(:id).limit(3).map(&:display_label).join("; ")
      more = count > 3 ? " and #{count - 3} more" : ""
      raise ConfigurationError,
        "This layout has #{count} wheelchair #{"space".pluralize(count)} without a companion seat: " \
        "#{labels}#{more}. Give each wheelchair space a companion seat in the same companion group, then publish the layout again."
    end

    def replacement_history?(configuration)
      event_seat_ids = configuration.event_seats.select(:id)
      configuration.seat_hold_sessions.exists? ||
        Ticket.where(event_seat_id: event_seat_ids).exists? ||
        AccessibleSeatRelease.where(event_seat_id: event_seat_ids).exists? ||
        SeatAuditEvent.where(event_seat_id: event_seat_ids).exists?
    end

    def create_event_seats!(configuration)
      mappings = configuration.event_price_zones.index_by(&:seating_price_zone_id)
      venue_layout.venue_seats.where(active: true).order(:id).find_each do |seat|
        mapping = mappings.fetch(seat.seating_price_zone_id)
        configuration.event_seats.create!(venue_seat: seat, ticket_type: mapping.ticket_type)
      end
    end

    def synchronize_inventory!(configuration, ticket_types)
      counts = configuration.event_seats.group(:ticket_type_id).count
      total = counts.values.sum
      if event.max_capacity.present? && event.max_capacity < total
        raise ConfigurationError, "Event capacity must cover all assigned seats"
      end
      ticket_types.each_value do |ticket_type|
        count = counts.fetch(ticket_type.id, 0)
        raise ConfigurationError, "Every mapped ticket type needs at least one seat" unless count.positive?
        raise ConfigurationError, "Seat inventory cannot be lower than tickets already sold" if count < ticket_type.quantity_sold

        ticket_type.update!(quantity_available: count)
      end
    end
  end
end

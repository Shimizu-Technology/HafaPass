# frozen_string_literal: true

module Seating
  class MapPresenter
    def self.call(configuration, at: Time.current, unlocked_ticket_type_ids: [], staff: false)
      new(configuration, at: at, unlocked_ticket_type_ids: unlocked_ticket_type_ids, staff: staff).call
    end

    # Seats of a switched-off type are unavailable to everyone, and buyers
    # see no ticket type or price for them, code or not. Seats of a
    # hidden type are sold online only with an access code that unlocks it
    # (staff box office sales see them); to anyone else they are unavailable
    # and carry no ticket type or price, so the map does not reveal them.
    def initialize(configuration, at:, unlocked_ticket_type_ids: [], staff: false)
      @configuration = configuration
      @at = at
      @unlocked_ticket_type_ids = unlocked_ticket_type_ids
      @staff = staff
    end

    def call
      event_seats = configuration.event_seats.includes(
        :active_tickets,
        :blocking_seat_holds,
        :ticket_type,
        venue_seat: [:seating_price_zone, { seating_row: :seating_section }]
      ).to_a
      @prices = PriceResolver.call(ticket_types: event_seats.map(&:ticket_type), at: at)
      fee_terms = Commerce::ServiceFee.terms
      @fees = @prices.transform_values do |price_cents|
        Commerce::ServiceFee.for_event(configuration.event, price_cents, terms: fee_terms)
      end
      {
        event_id: configuration.event_id,
        configuration_id: configuration.id,
        renderer: configuration.venue_layout.renderer,
        provider_chart_key: configuration.venue_layout.provider_chart_key,
        suspended: configuration.event.sales_suspended? || configuration.event.policy_hold?,
        organizer_suspended: configuration.event.organizer_sales_suspended_at.present?,
        platform_suspended: configuration.event.sales_suspended_at.present? || configuration.event.policy_hold?,
        suspension_reason: configuration.event.sales_suspended_at.present? ?
          configuration.event.sales_suspension_reason : configuration.event.organizer_sales_suspension_reason,
        hold_duration_seconds: HoldAllocator::HOLD_DURATION.to_i,
        sections: grouped_sections(event_seats)
      }
    end

    private

    attr_reader :configuration, :at

    def grouped_sections(event_seats)
      event_seats.group_by { |seat| seat.venue_seat.seating_row.seating_section }
        .sort_by { |section, _| [section.position, section.id] }
        .map do |section, section_seats|
          {
            id: section.id,
            name: section.name,
            code: section.code,
            rows: grouped_rows(section_seats)
          }
        end
    end

    def grouped_rows(event_seats)
      event_seats.group_by { |seat| seat.venue_seat.seating_row }
        .sort_by { |row, _| [row.position, row.id] }
        .map do |row, row_seats|
          {
            id: row.id,
            label: row.label,
            seats: row_seats.sort_by { |seat| [seat.venue_seat.position, seat.id] }.map { |seat| seat_json(seat) }
          }
        end
    end

    def seat_json(seat)
      venue_seat = seat.venue_seat
      released = seat.generally_released?(at: at)
      return locked_seat_json(seat, venue_seat) if locked?(seat.ticket_type)

      {
        id: seat.id,
        label: venue_seat.label,
        display_label: venue_seat.display_label,
        price_cents: @prices.fetch(seat.ticket_type_id),
        all_in_price_cents: @fees.fetch(seat.ticket_type_id).all_in_price_cents,
        service_fee_cents: @fees.fetch(seat.ticket_type_id).buyer_fee_cents,
        ticket_type_id: seat.ticket_type_id,
        ticket_type_name: seat.ticket_type.name,
        price_zone: {
          id: venue_seat.seating_price_zone_id,
          name: venue_seat.seating_price_zone.name,
          color: venue_seat.seating_price_zone.color
        },
        accessibility_kind: venue_seat.accessibility_kind,
        companion_group: venue_seat.companion_group,
        requires_accessibility_attestation: seat.accessible_inventory? && !released,
        generally_released: released,
        obstructed_view: venue_seat.obstructed_view,
        view_note: venue_seat.view_note,
        status: public_status(seat)
      }
    end

    # A switched-off type stays locked even with a code, like hidden types
    # without one: buyers see the seat as unavailable, with no type or price.
    def locked?(ticket_type)
      return false if @staff

      ticket_type.switched_off? || (ticket_type.hidden? && !@unlocked_ticket_type_ids.include?(ticket_type.id))
    end

    def locked_seat_json(seat, venue_seat)
      {
        id: seat.id,
        label: venue_seat.label,
        display_label: venue_seat.display_label,
        price_cents: nil,
        all_in_price_cents: nil,
        service_fee_cents: nil,
        ticket_type_id: nil,
        ticket_type_name: nil,
        price_zone: nil,
        accessibility_kind: venue_seat.accessibility_kind,
        companion_group: venue_seat.companion_group,
        requires_accessibility_attestation: false,
        generally_released: false,
        obstructed_view: venue_seat.obstructed_view,
        view_note: venue_seat.view_note,
        status: "unavailable"
      }
    end

    def public_status(seat)
      return "unavailable" if seat.ticket_type.switched_off?
      return "unavailable" unless seat.operational_status_available?
      return "sold" if seat.active_tickets.any?

      blocking = seat.blocking_seat_holds.any?
      blocking ? "held" : "available"
    end
  end
end

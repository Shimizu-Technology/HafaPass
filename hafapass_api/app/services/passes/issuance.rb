# frozen_string_literal: true

module Passes
  class Issuance
    def self.call(order:, parent_ticket:, included_events: nil, attendees: nil)
      new(order: order, parent_ticket: parent_ticket, included_events: included_events, attendees: attendees).call
    end

    # The nights a pass is bought with, stored on its ticket at insert: the
    # nights it is issued, and any night cancelled while its checkout was in
    # flight (after the order was created). A night cancelled before the buyer
    # started checkout, or added later, is not part of what they paid for
    # (Passes::NightRefunds). Returns [event ids, whether a night was missed].
    def self.basis(order, included_events)
      eligible = included_events.select(&:eligible_pass_night?).map(&:id)
      cancelled = included_events.reject(&:eligible_pass_night?).map(&:id)
      missed = if cancelled.any?
        EventStateChange.where(event_id: cancelled, action: "cancel")
          .where("occurred_at > ?", order.created_at).distinct.pluck(:event_id)
      else
        []
      end
      [(eligible + missed).uniq.sort, missed.any?]
    end

    def initialize(order:, parent_ticket:, included_events: nil, attendees: nil)
      @order = order
      @parent_ticket = parent_ticket
      @included_events = included_events
      @attendees = attendees
    end

    def call
      return [] unless parent_ticket.pass_parent?

      events = resolve_included_events.select(&:eligible_pass_night?)
      return [] if events.empty?

      existing = parent_ticket.child_tickets.pluck(:event_id, :pass_admission_number, :attendee_name, :attendee_email)
      existing_slots = existing.map { |event_id, number| [event_id, number] }.to_set
      # A sync copies current attendee details. Original checkout details may
      # belong to a previous holder after a transfer.
      previous_attendees = existing.index_by { |_, number| number }

      created = []
      events.each do |included_event|
        1.upto(parent_ticket.ticket_type.admissions_per_night) do |number|
          next if existing_slots.include?([included_event.id, number])

          details = Array(attendees)[number - 1].to_h
          _, _, previous_name, previous_email = previous_attendees[number]
          child = order.tickets.create!(
            event: included_event,
            ticket_type: parent_ticket.ticket_type,
            order_item: nil,
            parent_ticket: parent_ticket,
            pass_admission_number: number,
            attendee_name: details["attendee_name"].presence || previous_name || parent_ticket.attendee_name,
            attendee_email: details["attendee_email"].presence || previous_email || parent_ticket.attendee_email,
            holder_user: parent_ticket.holder_user,
            holder_email: parent_ticket.holder_email,
            qr_code: SecureRandom.uuid
          )
          child.issue_qr_code!
          RegistrationStockHistory.stamp!(events: [included_event], at: child.created_at)
          created << child
        end
      end
      created
    end

    private

    attr_reader :order, :parent_ticket, :included_events, :attendees

    def resolve_included_events
      return Array(included_events) unless included_events.nil?

      parent_ticket.ticket_type.ticket_type_included_events.includes(:included_event).map(&:included_event)
    end
  end
end

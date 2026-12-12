# frozen_string_literal: true

module Passes
  class Issuance
    def self.call(order:, parent_ticket:, included_events: nil, attendees: nil, child_slots: nil)
      new(order: order, parent_ticket: parent_ticket, included_events: included_events,
        attendees: attendees, child_slots: child_slots).call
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

    def initialize(order:, parent_ticket:, included_events: nil, attendees: nil, child_slots: nil)
      @order = order
      @parent_ticket = parent_ticket
      @included_events = included_events
      @attendees = attendees
      @child_slots = child_slots
    end

    def call
      return [] unless parent_ticket.pass_parent?

      resolved_events = resolve_included_events
      events = child_slots.nil? ? resolved_events.select(&:eligible_pass_night?) : resolved_events
      return [] if events.empty?

      existing = parent_ticket.child_tickets.pluck(:event_id, :pass_admission_number, :attendee_name, :attendee_email)
      existing_slots = existing.map { |event_id, number| [event_id, number] }.to_set
      # A sync copies current attendee details. Original checkout details may
      # belong to a previous holder after a transfer.
      previous_attendees = existing.index_by { |_, number| number }

      return issue_explicit_slots(events, existing_slots, previous_attendees) unless child_slots.nil?

      created = []
      events.each do |included_event|
        1.upto(parent_ticket.ticket_type.admissions_per_night) do |number|
          next if existing_slots.include?([included_event.id, number])

          child = create_child_ticket(included_event, number, previous_attendees[number])
          child.issue_qr_code!
          created << child
        end
      end
      created
    end

    private

    attr_reader :order, :parent_ticket, :included_events, :attendees, :child_slots

    def issue_explicit_slots(events, existing_slots, previous_attendees)
      events_by_id = events.index_by(&:id)
      created = []
      child_slots.each do |slot|
        included_event = events_by_id[slot[:event_id]]
        next unless included_event

        number = slot[:pass_admission_number]
        next if existing_slots.include?([included_event.id, number])

        extra_attrs = if slot[:cancelled]
          {
            status: :cancelled,
            cancelled_at: slot[:cancelled_at] || Time.current,
            cancellation_reason: slot[:cancellation_reason],
            scan_credential_version: 2,
            display_credential_version: 2
          }
        else
          {}
        end

        child = create_child_ticket(included_event, number, previous_attendees[number], extra_attrs: extra_attrs)
        unless slot[:cancelled]
          child.issue_qr_code!
          created << child
        end
        existing_slots.add([included_event.id, number])
      end
      created
    end

    def create_child_ticket(included_event, number, previous_attendee, extra_attrs: {})
      details = Array(attendees)[number - 1].to_h
      _, _, previous_name, previous_email = previous_attendee
      order.tickets.create!(
        {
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
        }.merge(extra_attrs)
      )
    end

    def resolve_included_events
      return Array(included_events) unless included_events.nil?

      parent_ticket.ticket_type.ticket_type_included_events.includes(:included_event).map(&:included_event)
    end
  end
end

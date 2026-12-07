# frozen_string_literal: true

module Admissions
  class DoorPayload
    VALUE_LIMIT = 80

    def self.call(ticket, required_waivers: nil, required_waivers_by_event: nil, event: ticket.event)
      new(ticket, required_waivers: required_waivers, required_waivers_by_event: required_waivers_by_event, event: event).as_json
    end

    def initialize(ticket, required_waivers: nil, required_waivers_by_event: nil, event: ticket.event)
      @ticket = ticket
      @required_waivers = required_waivers
      @required_waivers_by_event = required_waivers_by_event
      @event = event
    end

    def as_json
      type = @ticket.ticket_type
      attendee = @ticket.attendee_name.to_s.strip.presence || "Guest"
      waiver_signed = Waivers::TicketStatus.for(
        @ticket,
        required_waivers: @required_waivers,
        required_waivers_by_event: @required_waivers_by_event,
        include_active_link: false
      ).waiver_signed?
      id_check = IdEvidence.rule(@event, type)
      age_label = "CHECK ID · #{id_check.fetch('min_age')}+" if id_check
      payload = {
        **Passes::TicketPayload.child_admission_json(@ticket),
        attendee_name: attendee,
        ticket_type_name: type.name,
        door_check_mode: id_check ? "verify" : type.door_check_mode,
        door_alert_label: age_label ? [age_label, type.door_alert_label.presence].compact.join(" · ") : type.door_alert_label,
        stored_door_check_mode: type.door_check_mode,
        stored_door_alert_label: type.door_alert_label,
        door_instructions: type.door_instructions,
        door_fields: door_fields,
        waiver_signed: waiver_signed
      }
      payload[:id_check] = id_check if id_check
      if type.scanner_show_buyer?
        buyer = @ticket.order.buyer_name.to_s.strip.presence
        payload[:buyer_name] = buyer if buyer && !buyer.casecmp?(attendee)
      end
      label = sponsor_comp_label
      payload[:sponsor_comp_label] = label if label
      payload
    end

    private

    def sponsor_comp_label
      # Pass children have no allocation of their own; resolve through the
      # parent ticket. Contact fields (email, phone) are never included here.
      allocation = @ticket.inventory_allocation || @ticket.parent_ticket&.inventory_allocation
      return unless allocation&.sponsor_package_id
      name = allocation.sponsor_package&.sponsor&.name.to_s.strip.presence
      return unless name
      "Sponsor comp · #{name}"
    end

    def door_fields
      @ticket.effective_registration_responses
        .select do |response|
          question = response.registration_question
          question.show_on_scanner? && question.applies_to_ticket_type?(@ticket.ticket_type_id)
        end
        .sort_by { |response| [response.ticket_id ? 0 : 1, response.registration_question.position, response.registration_question_id] }
        .filter_map do |response|
          value = format_answer(response.answer, response.registration_question.kind)
          { label: response.registration_question.prompt, value: value } if value
        end
    end

    def format_answer(answer, kind)
      answer = answer["value"] if answer.is_a?(Hash)
      value = case kind
      when "checkbox" then "Yes" if answer == true
      when "multi_select" then Array(answer).grep(String).filter_map { |choice| choice.strip.presence }.join(", ")
      else answer.to_s.strip if answer.is_a?(String) || answer.is_a?(Numeric)
      end
      value.presence&.truncate(VALUE_LIMIT, omission: "…")
    end
  end
end

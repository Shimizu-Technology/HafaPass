# frozen_string_literal: true

module Admissions
  # Returns door rows for the box-office admission context endpoint. Each row
  # is keyed by (selling type, admission event) and carries the effective age
  # rule, service day, and stored type verification mode. For restricted types
  # the response derives door_check_mode: "verify" and prefixes the age alert,
  # regardless of the stored door_check_mode on the ticket type. These derived
  # fields are exclusive to scanner preview, signed manifests and box-office
  # admission context — the shared event and ticket-type editor responses keep
  # the stored values.
  class BoxOfficeContext
    def self.call(event:, at: Time.current)
      new(event: event, at: at).call
    end

    def initialize(event:, at:)
      @event = event
      @at = at
    end

    def call
      types = @event.ticket_types.includes(ticket_type_included_events: :included_event).to_a
      rows = []

      types.each do |type|
        admission_events = if type.pass?
          type.ticket_type_included_events.filter_map(&:included_event)
        else
          [@event]
        end

        admission_events.each do |admission_event|
          min_age = AgeRestrictions::Resolver.effective_min_age(
            event: admission_event, ticket_type: type
          )
          restricted = min_age.present? && [18, 21].include?(min_age)
          service_day = admission_event.occupancy_day_for(@at)

          effective_mode = restricted ? "verify" : type.door_check_mode
          effective_alert = if restricted
            age_prefix = "CHECK ID · #{min_age}+"
            [age_prefix, type.door_alert_label.presence].compact.join(" · ")
          else
            type.door_alert_label
          end

          rows << {
            ticket_type_id: type.id,
            ticket_type_name: type.name,
            admission_event_id: admission_event.id,
            admission_event_title: admission_event.title,
            min_age: min_age,
            restricted: restricted,
            rule_version: admission_event.age_rule_version,
            service_day: service_day.iso8601,
            door_check_mode: effective_mode,
            door_alert_label: effective_alert,
            stored_door_check_mode: type.door_check_mode,
            stored_door_alert_label: type.door_alert_label,
            admissions_per_night: type.admissions_for_pass
          }
        end
      end

      rows.sort_by! { |r| [r[:ticket_type_id], r[:admission_event_id]] }
    end
  end
end

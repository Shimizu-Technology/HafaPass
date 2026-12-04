# frozen_string_literal: true

module AgeRestrictions
  class Resolver
    INITIAL_DISCLOSURE_VERSION = "age-photo-id-v1"
    ENFORCEMENT_ENV_VAR = "HAFAPASS_ENFORCE_AGE_ACKNOWLEDGEMENT"
    REFRESH_REQUIRED_CODE = "age_confirmation_refresh_required"
    REFRESH_REQUIRED_MESSAGE = "Please refresh to confirm age"

    MIN_AGES = {
      "all_ages" => nil,
      "eighteen_plus" => 18,
      "twenty_one_plus" => 21,
      0 => nil,
      1 => 18,
      2 => 21
    }.freeze

    class << self
      def enforcement_enabled?
        ActiveModel::Type::Boolean.new.cast(ENV[ENFORCEMENT_ENV_VAR]) == true
      end

      def min_age_for(rule)
        key = rule.is_a?(Symbol) ? rule.to_s : rule
        MIN_AGES[key]
      end

      def effective_min_age(event:, ticket_type: nil)
        event_age = min_age_for(event&.age_restriction)
        override_age = if ticket_type&.respond_to?(:age_restriction_override)
          min_age_for(ticket_type.age_restriction_override)
        end
        [event_age, override_age].compact.max
      end

      def disclosure_for(event:)
        _ = event
        {
          disclosure_version: INITIAL_DISCLOSURE_VERSION,
          no_refund_disclosed: false
        }
      end

      def admission_events_for(event:, ticket_type:, events_by_id: {})
        if ticket_type.pass?
          links = if ticket_type.association(:ticket_type_included_events).loaded?
            ticket_type.ticket_type_included_events
          else
            ticket_type.ticket_type_included_events.includes(:included_event)
          end
          links.filter_map { |link| events_by_id[link.included_event_id] || link.included_event }
            .select(&:eligible_pass_night?)
        else
          [events_by_id[event.id] || event].compact
        end
      end

      def resolve_scope(event:, ticket_types:, events_by_id: {})
        pairs = {}
        Array(ticket_types).compact.uniq(&:id).each do |ticket_type|
          admission_events_for(event: event, ticket_type: ticket_type, events_by_id: events_by_id).each do |admission_event|
            min_age = effective_min_age(event: admission_event, ticket_type: ticket_type)
            next if min_age.nil?

            pair_key = [ticket_type.id, admission_event.id]
            next if pairs.key?(pair_key)

            disclosure = disclosure_for(event: admission_event)
            pairs[pair_key] = {
              "selling_ticket_type_id" => ticket_type.id,
              "admission_event_id" => admission_event.id,
              "min_age" => min_age,
              "rule_version" => admission_event.age_rule_version,
              "disclosure_version" => disclosure.fetch(:disclosure_version),
              "timezone" => admission_event.timezone,
              "no_refund_disclosed" => disclosure.fetch(:no_refund_disclosed)
            }
          end
        end
        pairs.keys.sort.map { |key| pairs.fetch(key) }
      end

      def comparable_scope(scope)
        Array(scope).map do |entry|
          {
            "admission_event_id" => entry.fetch("admission_event_id"),
            "disclosure_version" => entry.fetch("disclosure_version"),
            "min_age" => entry.fetch("min_age"),
            "rule_version" => entry.fetch("rule_version"),
            "selling_ticket_type_id" => entry.fetch("selling_ticket_type_id")
          }
        end.sort_by { |entry| [entry.fetch("selling_ticket_type_id"), entry.fetch("admission_event_id")] }
      end
    end
  end
end

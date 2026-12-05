# frozen_string_literal: true

module Commerce
  module PublicPassAvailability
    CODE = "ticket_selection_unavailable"
    MESSAGE = "A selected ticket option is currently unavailable."

    class Unavailable < StandardError; end

    module_function

    def blocked_type_ids(event:, ticket_types:, events_by_id: {}, allow_live_money_proof: false)
      restricted_nights = ticket_types.select(&:pass?).to_h do |ticket_type|
        nights = AgeRestrictions::Resolver.admission_events_for(event: event, ticket_type: ticket_type, events_by_id: events_by_id)
        [ticket_type.id, nights.select { |night| AgeRestrictions::Resolver.effective_min_age(event: night, ticket_type: ticket_type) }]
      end
      if OrganizerProfile.verification_gate_enabled?
        ActiveRecord::Associations::Preloader.new(records: restricted_nights.values.flatten, associations: :organizer_profile).call
      end

      restricted_nights.filter_map do |type_id, nights|
        type_id if nights.any? { |night| !night.publicly_showable_pass_night?(allow_live_money_proof: allow_live_money_proof) }
      end.to_set
    end
  end
end

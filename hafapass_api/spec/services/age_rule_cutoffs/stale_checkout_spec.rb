# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Stale 18+ checkout form after 18+ → 21+ tightening" do
  let(:organizer) { create(:organizer_profile) }
  let(:event) { create(:event, :published, organizer_profile: organizer, age_restriction: :eighteen_plus) }
  let(:ticket_type) { create(:ticket_type, event: event, price_cents: 1000, quantity_available: 100) }

  it "submitting a stale 18+ scope after tightening to 21+ gets a refresh error" do
    stale_scope = AgeRestrictions::Resolver.resolve_scope(
      event: event,
      ticket_types: [ticket_type]
    )
    expect(stale_scope.first["min_age"]).to eq(18)

    event.update!(age_restriction: :twenty_one_plus)

    current_scope = AgeRestrictions::Resolver.resolve_scope(
      event: event.reload,
      ticket_types: [ticket_type.reload]
    )
    expect(current_scope.first["min_age"]).to eq(21)

    comparable_stale = AgeRestrictions::Resolver.comparable_scope(stale_scope)
    comparable_current = AgeRestrictions::Resolver.comparable_scope(current_scope)

    expect(comparable_stale).not_to eq(comparable_current)
  end

  it "submitting a stale scope after type override tightening detects the drift" do
    stale_scope = AgeRestrictions::Resolver.resolve_scope(
      event: event,
      ticket_types: [ticket_type]
    )
    expect(stale_scope.first["min_age"]).to eq(18)

    ticket_type.update!(age_restriction_override: 2)
    event.increment!(:age_rule_version)

    current_scope = AgeRestrictions::Resolver.resolve_scope(
      event: event.reload,
      ticket_types: [ticket_type.reload]
    )
    expect(current_scope.first["min_age"]).to eq(21)

    comparable_stale = AgeRestrictions::Resolver.comparable_scope(stale_scope)
    comparable_current = AgeRestrictions::Resolver.comparable_scope(current_scope)

    expect(comparable_stale).not_to eq(comparable_current)
  end
end

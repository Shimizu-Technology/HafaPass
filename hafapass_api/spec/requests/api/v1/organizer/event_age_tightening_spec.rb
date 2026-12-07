# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Event age tightening via PATCH /organizer/events/:id", type: :request do
  let(:profile) { create(:organizer_profile) }
  let(:organization) { profile.organization }
  let(:event) do
    create(:event, :published, organizer_profile: profile, age_restriction: :all_ages,
      starts_at: 2.hours.from_now, ends_at: 6.hours.from_now,
      doors_open_at: 1.hour.from_now,
      venue_name: "Original Venue", venue_address: "123 Main St", venue_city: "Hagåtña")
  end
  let!(:ticket_type) { create(:ticket_type, event: event) }
  let!(:type_with_override) { create(:ticket_type, event: event, age_restriction_override: 2) }
  let(:user) { profile.user }
  let(:headers) { auth_headers(user).merge("X-Organization-Id" => organization.id.to_s) }

  it "creates two independent EventChange/dispatch pairs when tightening age AND changing venue" do
    patch "/api/v1/organizer/events/#{event.id}",
      params: {
        age_restriction: "eighteen_plus",
        venue_name: "New Venue",
        change_reason: "Venue moved and age requirement updated"
      },
      headers: headers

    expect(response).to have_http_status(:ok)

    changes = event.reload.event_changes.order(:id)
    age_changes = changes.select { |c| c.change_type == "age_restriction_changed" }
    venue_changes = changes.select { |c| c.change_type == "venue_changed" }

    expect(age_changes.size).to eq(1)
    expect(venue_changes.size).to eq(1)

    expect(age_changes.first.notice_dispatch).to be_present
    expect(venue_changes.first.notice_dispatch).to be_present

    age_change = age_changes.first
    expect(age_change.urgent).to be true
    expect(age_change.after_data["rules"]).to be_an(Array)
  end

  it "respects age_restriction_override — a type already 21+ does not get a false cutoff when event tightens to 18+" do
    patch "/api/v1/organizer/events/#{event.id}",
      params: {
        age_restriction: "eighteen_plus",
        change_reason: "Age requirement updated"
      },
      headers: headers

    expect(response).to have_http_status(:ok)

    cutoffs = AgeRuleCutoff.where(admission_event_id: event.id, provenance: "locked_edit")
    cutoff_type_ids = cutoffs.pluck(:selling_ticket_type_id)

    expect(cutoff_type_ids).to include(ticket_type.id)
    expect(cutoff_type_ids).not_to include(type_with_override.id)
  end

  it "returns age_warnings when tightening near doors" do
    event.update!(doors_open_at: 30.minutes.from_now)

    patch "/api/v1/organizer/events/#{event.id}",
      params: { age_restriction: "eighteen_plus", change_reason: "Age updated" },
      headers: headers

    expect(response).to have_http_status(:ok)
    json = response.parsed_body
    expect(json["age_warnings"]).to be_present
  end

  it "does not create age_restriction_changed when no effective pair actually changed" do
    type_with_override
    event.ticket_types.where.not(id: type_with_override.id).destroy_all

    patch "/api/v1/organizer/events/#{event.id}",
      params: { age_restriction: "eighteen_plus", change_reason: "Age updated" },
      headers: headers

    expect(response).to have_http_status(:ok)
    expect(event.reload.event_changes.where(change_type: "age_restriction_changed").count).to eq(0)
  end
end

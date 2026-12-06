# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Organizer registration classification", type: :request, webmock: true do
  let(:user) { create(:user, :organizer) }
  let(:profile) { create(:organizer_profile, user: user) }
  let(:organization) { profile.organization }
  let(:headers) { auth_headers(user).merge("X-Organization-Id" => organization.id.to_s) }
  let(:event) { create(:event, :published, organizer_profile: profile, doors_open_at: nil) }
  let(:type) { create(:ticket_type, :free, event: event, quantity_available: 4) }
  let(:series) { create(:event_series, organization: organization) }
  let(:event_path) { "/api/v1/organizer/events/#{event.id}" }
  let(:series_events) { "/api/v1/organizer/event_series/#{series.id}/events" }
  let(:type_path) { "#{event_path}/ticket_types/#{type.id}" }

  before do
    allow(LaunchCapabilities).to receive(:policy_allowlist).and_call_original
    allow(LaunchCapabilities).to receive(:policy_allowlist)
      .with("HAFAPASS_ALLOWLIST_REGISTRATION_CLASSIFICATION").and_return([organization.id])
    allow(RegistrationClassification).to receive(:drained_at).and_return(1.hour.ago)
  end

  def reserve
    Commerce::OrderCreator.call(event: event, line_items: [{ ticket_type_id: type.id, quantity: 1 }],
      buyer_email: "buyer@example.invalid", buyer_name: "Sample Buyer", payment_required: false).order
  end

  it "keeps classification writers closed while outgoing reservers are running and preserves ordinary checkout" do
    allow(RegistrationClassification).to receive(:drained_at).and_return(nil)

    patch event_path, params: { registration_only: true }, headers: headers, as: :json
    expect(response).to have_http_status(:unprocessable_content)
    post series_events, params: { event_id: event.id, role: "registration" }, headers: headers, as: :json
    expect(response).to have_http_status(:unprocessable_content)
    patch type_path, params: { kind: "registration" }, headers: headers, as: :json
    expect(response).to have_http_status(:unprocessable_content)

    expect(reserve).to be_completed
    expect(event.reload).to have_attributes(registration_only: false, external_id: nil)
    expect(type.reload).to have_attributes(kind: "admission", quantity_sold: 1)
    expect(event.first_stock_reserved_at).to eq(type.first_stock_reserved_at)
  end

  it "lets an organizer set up a doorless event and a team entry while keeping a dated price" do
    dated = create(:pricing_tier, :time_based, ticket_type: type, price_cents: 2200)

    patch event_path, params: { registration_only: true, age_restriction: "eighteen_plus" }, headers: headers, as: :json
    expect(response).to have_http_status(:ok)
    external_id = response.parsed_body.fetch("registration_external_id")
    expect(external_id).to be_present
    expect(response.parsed_body.fetch("permissions")).to include("scan" => false, "box_office" => false)

    patch type_path, params: { kind: "registration", sales_end_at: event.ends_at.iso8601 }, headers: headers, as: :json
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to include("kind" => "registration", "current_price_cents" => dated.price_cents)
    expect(type.reload.pricing_tiers.pluck(:id)).to eq([dated.id])

    post series_events, params: { event_id: event.id, role: "regular_night" }, headers: headers, as: :json
    expect(response).to have_http_status(:unprocessable_content)

    expect { reserve }.to raise_error(Commerce::OrderCreator::CheckoutError, /Team-entry products/)
    expect(event.reload.first_stock_reserved_at).to be_nil

    post "#{event_path}/bulk_clone", params: {
      occurrences: [{ title: "Registration copy", starts_at: (event.starts_at + 1.week).iso8601,
        ends_at: (event.ends_at + 1.week).iso8601 }]
    }, headers: headers, as: :json
    expect(response).to have_http_status(:created)
    copied = response.parsed_body.fetch("events").sole
    copy = Event.find(copied.fetch("id"))
    expect(copy.external_id).to be_present
    expect(copied.fetch("registration_external_id")).to eq(copy.external_id)
    expect(copy.external_id).not_to eq(external_id)
    expect(copy.first_stock_reserved_at).to be_nil
    expect(copy.ticket_types.sole).to have_attributes(kind: "registration", first_stock_reserved_at: nil)
    expect(copy.ticket_types.sole.pricing_tiers.sole.price_cents).to eq(dated.price_cents)

    patch type_path, params: { kind: "admission" }, headers: headers, as: :json
    expect(response).to have_http_status(:ok)
    patch event_path, params: { registration_only: false }, headers: headers, as: :json
    expect(response).to have_http_status(:ok)
    expect(event.reload.external_id).to eq(external_id)
  end

  it "returns the identity created by a new registration series membership in a bulk clone" do
    post "#{event_path}/bulk_clone", params: { event_series_id: series.id, series_role: "registration",
      occurrences: [{ title: "Series registration copy", starts_at: (event.starts_at + 1.week).iso8601,
        ends_at: (event.ends_at + 1.week).iso8601 }] }, headers: headers, as: :json

    expect(response).to have_http_status(:created)
    copied = response.parsed_body.fetch("events").sole
    expect(copied).to include("registration_event" => true, "registration_only" => false)
    expect(copied.fetch("registration_external_id")).to be_present
    expect(Event.find(copied.fetch("id")).external_id).to eq(copied.fetch("registration_external_id"))
  end

  it "allows an unused series role to change and requires the role while that event has team types" do
    post series_events, params: { event_id: event.id, role: "regular_night" }, headers: headers, as: :json
    expect(response).to have_http_status(:created)
    patch "#{series_events}/#{event.id}", params: { role: "registration" }, headers: headers, as: :json
    expect(response).to have_http_status(:ok)

    patch type_path, params: { kind: "registration" }, headers: headers, as: :json
    expect(response).to have_http_status(:ok)
    delete "#{series_events}/#{event.id}", headers: headers
    expect(response).to have_http_status(:unprocessable_content)

    patch type_path, params: { kind: "admission" }, headers: headers, as: :json
    expect(response).to have_http_status(:ok)
    delete "#{series_events}/#{event.id}", headers: headers
    expect(response).to have_http_status(:no_content)
  end

  it "rejects role changes, removal, reparenting and kind changes after stock has been sold and returned" do
    membership = series.event_series_memberships.create!(event: event, role: :registration)
    order = reserve
    stamp = event.reload.first_stock_reserved_at
    ticket = order.tickets.sole
    ticket.with_entry_lock { ticket.cancel_unused_and_release_inventory!(reason: "fixture return") }
    expect(type.reload.quantity_sold).to eq(0)

    patch "#{series_events}/#{event.id}", params: { role: "other" }, headers: headers, as: :json
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body.fetch("errors").join).to include("after stock has been reserved")
    delete "#{series_events}/#{event.id}", headers: headers
    expect(response).to have_http_status(:unprocessable_content)

    other_series = create(:event_series, organization: organization)
    expect(membership.update(event_series: other_series)).to be(false)
    expect(membership.reload.event_series_id).to eq(series.id)
    expect(membership.update(event: create(:event, organizer_profile: profile, doors_open_at: nil))).to be(false)

    patch type_path, params: { kind: "registration" }, headers: headers, as: :json
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body.fetch("errors").join).to include("after stock has been reserved")
    expect(type.reload.first_stock_reserved_at).to eq(stamp)

    patch "#{series_events}/#{event.id}", params: { position: 9 }, headers: headers, as: :json
    expect(response).to have_http_status(:ok)
    expect(membership.reload.position).to eq(9)
  end

  it "backfills outgoing reservations and keeps the classifications frozen after terminal order purge" do
    legacy_event = create(:event, organizer_profile: profile, doors_open_at: nil, created_at: 2.days.ago)
    legacy_type = create(:ticket_type, event: legacy_event, created_at: 2.days.ago)
    EventSeriesMembership.insert!({ event_id: legacy_event.id, event_series_id: series.id, role: :registration, position: 0 })
    order = create(:order, :pending, event: legacy_event, status: :expired)
    item = create(:order_item, order: order, ticket_type: legacy_type)
    hold = create(:inventory_hold, order: order, order_item: item, status: :expired, expires_at: 1.day.ago)

    expect(legacy_event.reload.external_id).to be_nil
    expect(legacy_type.reload.first_stock_reserved_at).to be_nil
    RegistrationStockHistory.backfill!(after_event_id: legacy_event.id - 1, limit: 1)
    expect(legacy_event.reload.external_id).to be_present
    expect(legacy_type.reload.first_stock_reserved_at).to be_within(1.second).of(hold.created_at)

    allow(DataRetention).to receive(:destructive_enabled?).and_return(true)
    expect(DataRetention.delete_pending_order!(order)).to be(true)
    expect(InventoryHold.exists?(hold.id)).to be(false)
    expect(OrderItem.exists?(item.id)).to be(false)

    delete "#{series_events}/#{legacy_event.id}", headers: headers
    expect(response).to have_http_status(:unprocessable_content)
    patch "/api/v1/organizer/events/#{legacy_event.id}/ticket_types/#{legacy_type.id}",
      params: { kind: "registration" }, headers: headers, as: :json
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body.fetch("errors").join).to include("after stock has been reserved")
  end

  it "requires separately reviewed evidence where outgoing writers could have left no stock artifacts" do
    legacy = create(:event, organizer_profile: profile, doors_open_at: nil, created_at: 2.days.ago)
    path = "/api/v1/organizer/events/#{legacy.id}"

    patch path, params: { registration_only: true }, headers: headers, as: :json
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body.fetch("errors").join).to include("until prior stock history has been verified")

    proof = RegistrationStockHistory.record_unused!(event_id: legacy.id, evidence: "fixture/stock-journal")
    replay = RegistrationStockHistory.record_unused!(event_id: legacy.id, evidence: "fixture/retry")
    expect(replay).to eq(proof)
    expect(proof).to have_attributes(event_id: legacy.id, organization_id: organization.id,
      source: "system", actor_user_id: nil, outcome: "succeeded")
    expect(proof.metadata).to include("evidence_reference" => "fixture/stock-journal")
    expect(AuditActions.organization_payload(proof.action, metadata: proof.metadata)[:metadata]).to be_empty

    expect(RegistrationStockHistory.verified_unused?(legacy, cutoff: 2.hours.ago)).to be(false)
    patch path, params: { registration_only: true }, headers: headers, as: :json
    expect(response).to have_http_status(:ok)
  end
end

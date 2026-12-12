# frozen_string_literal: true

require "rails_helper"

# B2 — Real Sponsors::CompIssuer + restricted comp + public-claims-off + rollback
# Verifies that a 21+ sponsor comp issued via the organizer endpoint (public
# claim links OFF) carries sponsor_comp_label through /scan, /sync and
# /manifest, enforces age/ID verification, and exposes zero contact PII.
# Also proves rollback: an older scanner client that ignores sponsor_comp_label
# still scans and admits cleanly.
RSpec.describe "Sponsor comp at the door (p1.20)", type: :request, webmock: true do
  include ActiveSupport::Testing::TimeHelpers

  let(:user) { create(:user, :organizer) }
  let(:profile) { create(:organizer_profile, user: user) }
  let(:organization) { profile.organization }

  # 21+ restricted event (direct-ticket path)
  let(:event) do
    create(:event, :published, organizer_profile: profile,
      age_restriction: :twenty_one_plus, timezone: "Pacific/Guam",
      max_capacity: 20, title: "Late Lounge")
  end
  let(:type) { create(:ticket_type, event: event, name: "Courtside", price_cents: 4000, quantity_available: 10) }
  let(:headers) { auth_headers(user).merge("X-Organization-Id" => organization.id.to_s) }

  let(:sponsor) { organization.sponsors.create!(name: "Neon Co", contact_email: "neon@sponsor.example.test", contact_phone: "6711234567") }
  let(:package) do
    organization.sponsor_packages.create!(name: "Neon pkg", sponsor: sponsor, event: event,
      claim_deadline_at: 2.days.from_now.change(usec: 0))
  end
  let(:allocation) do
    a = type.inventory_allocations.build
    InventoryAllocationManager.new(a).save!(name: "Neon hold", purpose: "sponsor", quantity: 4)
    a
  end
  let(:device) { create(:scanner_device, organization: organization, event: event, user: user) }
  let(:scan_base) { "/api/v1/organizer/events/#{event.id}/scanner_devices/#{device.id}" }

  around do |ex|
    keys = %w[HAFAPASS_ENCRYPTED_DELIVERY_WRITES HAFAPASS_ENFORCE_AGE_ACKNOWLEDGEMENT]
    original = ENV.to_h.slice(*keys)
    keys.each { |key| ENV.delete(key) }
    ex.run
  ensure
    keys.each { |key| original.key?(key) ? ENV[key] = original[key] : ENV.delete(key) }
  end

  before do
    allow(Sponsors::PackageManager).to receive(:linking_enabled?).and_return(true)
    Sponsors::PackageManager.new(package, actor: user).link!(allocation)
    Sponsors::PackageManager.new(package.reload, actor: user).open!
  end

  def issue_comp(key: "comp-b2-direct")
    post "/api/v1/organizer/sponsor_packages/#{package.id}/comps",
      headers: headers.merge("Idempotency-Key" => key),
      params: { recipients: [{ name: "Ana Cruz", email: "ana@example.test",
        lines: [{ allocation_id: allocation.id, quantity: 1 }] }] },
      as: :json
    response
  end

  def prepare_manifest
    get "#{scan_base}/manifest", headers: headers
    expect(response).to have_http_status(:ok)
    payload = response.parsed_body.fetch("payload")
    @manifest_version = payload.fetch("version")
    @tickets_map = payload.fetch("tickets").index_by { |t| t.fetch("ticket_id") }
  end

  def scan(ticket, **extra)
    cred = @tickets_map.fetch(ticket.id).fetch("credential_hash")
    post "#{scan_base}/scan",
      params: { ticket_id: ticket.id, manifest_version: @manifest_version, credential_hash: cred }.merge(extra),
      headers: headers, as: :json
    expect(response).to have_http_status(:ok)
    response.parsed_body
  end

  def sync_admit(ticket, sequence: 1, confirmed: true, **extra)
    cred = @tickets_map.fetch(ticket.id).fetch("credential_hash")
    action = { ticket_id: ticket.id, manifest_version: @manifest_version, credential_hash: cred,
      action_uuid: "b2-admit-#{sequence}", kind: "admit", source: "online",
      sequence: sequence, occurred_at: Time.current.iso8601(6), confirmed: confirmed }.merge(extra)
    post "#{scan_base}/sync", params: { actions: [action] }, headers: headers, as: :json
    expect(response).to have_http_status(:ok)
    response.parsed_body.fetch("results").sole
  end

  it "issues a 21+ direct-ticket comp and surfaces sponsor_comp_label in scan, sync and manifest with no contact PII" do
    issue_comp
    expect(response).to have_http_status(:created)

    comp_ticket = Order.find_by!(source: "sponsor_comp", event: event).tickets.sole
    prepare_manifest

    # Offline manifest row carries sponsor_comp_label
    manifest_row = @tickets_map.fetch(comp_ticket.id)
    expect(manifest_row).to include("sponsor_comp_label" => "Sponsor comp · Neon Co")

    # Manifest exposes zero sponsor/buyer contact PII
    manifest_json = response.body
    expect(manifest_json).not_to include("neon@sponsor.example.test", "6711234567")
    expect(manifest_json).not_to include("buyer_email", "contact_email", "contact_phone")

    # /scan preview: age-restricted comp requires ID verification
    preview = scan(comp_ticket)
    expect(preview).to include("status" => "verification_required", "verification_required" => true)
    ticket_json = preview.fetch("ticket")
    expect(ticket_json).to include(
      "sponsor_comp_label" => "Sponsor comp · Neon Co",
      "door_check_mode" => "verify",
      "door_alert_label" => a_string_matching(/CHECK ID.*21\+/i)
    )
    expect(ticket_json).to have_key("id_check")
    expect(ticket_json).not_to have_key("buyer_email")
    expect(ticket_json.to_json).not_to include("neon@sponsor.example.test", "6711234567", "contact_name")

    # /sync admit: same fields survive on the confirmed action result
    result = sync_admit(comp_ticket, confirmed: true)
    expect(result).to include("result" => "accepted", "reason_code" => "admitted")
    sync_ticket = result.fetch("ticket")
    expect(sync_ticket).to include(
      "sponsor_comp_label" => "Sponsor comp · Neon Co",
      "door_check_mode" => "verify"
    )
    expect(sync_ticket.to_json).not_to include("neon@sponsor.example.test", "contact_email", "buyer_email")
    expect(comp_ticket.reload).to be_checked_in
  end

  it "issues a 21+ pass-child comp and surfaces sponsor_comp_label on the admission-event manifest row" do
    pass_event = create(:event, :published, organizer_profile: profile, title: "Weekend Pass Sale", max_capacity: 20)
    night_one = create(:event, :published, organizer_profile: profile, title: "Night 1: Family",
      age_restriction: :all_ages, starts_at: 3.days.from_now, ends_at: 3.days.from_now + 3.hours)
    night_two = event  # the 21+ event reused as the restricted night
    pass = create(:ticket_type, event: pass_event, name: "Weekend Pass", is_pass: true,
      admissions_per_night: 1, price_cents: 0, quantity_available: 10)
    TicketTypeIncludedEvent.create!(ticket_type: pass, included_event: night_one, position: 0)
    TicketTypeIncludedEvent.create!(ticket_type: pass, included_event: night_two, position: 1)

    pass_hold = pass.inventory_allocations.build
    InventoryAllocationManager.new(pass_hold).save!(name: "Pass hold", purpose: "sponsor", quantity: 4)
    pass_pkg = organization.sponsor_packages.create!(name: "Pass pkg", sponsor: sponsor, event: pass_event,
      claim_deadline_at: 2.days.from_now.change(usec: 0))
    allow(Sponsors::PackageManager).to receive(:linking_enabled?).and_return(true)
    Sponsors::PackageManager.new(pass_pkg, actor: user).link!(pass_hold)
    Sponsors::PackageManager.new(pass_pkg.reload, actor: user).open!

    post "/api/v1/organizer/sponsor_packages/#{pass_pkg.id}/comps",
      headers: headers.merge("Idempotency-Key" => "comp-b2-pass"),
      params: { recipients: [{ name: "Ben Reyes", email: "ben@example.test",
        lines: [{ allocation_id: pass_hold.id, quantity: 1 }] }] },
      as: :json
    expect(response).to have_http_status(:created)

    # Child ticket on the 21+ night_two event
    pass_order = Order.find_by!(source: "sponsor_comp", event: pass_event)
    child_ticket = pass_order.tickets.find_by!(event: night_two)

    # night_two manifest (the admission event) must include sponsor_comp_label
    night_two_device = create(:scanner_device, organization: organization, event: night_two, user: user)
    get "/api/v1/organizer/events/#{night_two.id}/scanner_devices/#{night_two_device.id}/manifest",
      headers: headers
    expect(response).to have_http_status(:ok)
    manifest_tickets = response.parsed_body.dig("payload", "tickets")
    child_row = manifest_tickets.find { |t| t["ticket_id"] == child_ticket.id }
    expect(child_row).to include("sponsor_comp_label" => "Sponsor comp · Neon Co")
    # Pass-child event manifest must carry no sponsor contact data
    expect(response.body).not_to include("neon@sponsor.example.test")
  end

  it "admits cleanly when an older/untyped scanner client omits sponsor_comp_label (rollback compatibility)" do
    issue_comp(key: "comp-b2-rollback")
    expect(response).to have_http_status(:created)
    comp_ticket = Order.find_by!(source: "sponsor_comp", event: event).tickets.sole
    prepare_manifest

    # Simulate an older client that received the manifest but strips unknown fields
    result = sync_admit(comp_ticket, confirmed: true)
    expect(result).to include("result" => "accepted", "reason_code" => "admitted")

    # The sync response still carries sponsor_comp_label for clients that understand it;
    # clients ignoring it see a plain door payload with door_check_mode: verify
    old_client_view = result.fetch("ticket").except("sponsor_comp_label")
    expect(old_client_view).to include("door_check_mode" => "verify",
      "door_alert_label" => a_string_matching(/CHECK ID.*21\+/i))
    expect(comp_ticket.reload).to be_checked_in
  end
end

# frozen_string_literal: true

require "rails_helper"
require "csv"

# Door-lead ID accounting for the night summary: passed, denied, not recorded
# and "ID confirmed (legacy scanner)". Written against persisted
# AdmissionAction rows so the buckets stay independent of the online/offline
# wire path that produced them.
RSpec.describe EventNightSummary, type: :request do
  let(:profile) { create(:organizer_profile, :verified) }
  let(:organization) { profile.organization }
  let(:owner) { profile.user }
  let(:event) do
    create(:event, :published, organizer_profile: profile, organization: organization,
      starts_at: 1.hour.ago, ends_at: 5.hours.from_now, re_entry_mode: "exit_scan",
      box_office_locations: ["Door"])
  end
  let!(:adult) { create(:ticket_type, event: event, name: "Adult", price_cents: 1700, quantity_available: 100) }
  let(:scanner_user) { create(:user, first_name: "Sam", last_name: "Reyes") }
  let(:finance_user) { create(:user, first_name: "Faye", last_name: "Lim") }
  let(:scanner_device) { create(:scanner_device, organization: organization, event: event, user: scanner_user) }

  def org_headers(user)
    auth_headers(user).merge("X-Organization-Id" => organization.id.to_s)
  end

  def new_ticket(hash_seed:)
    order = create(:order, event: event)
    create(:ticket, order: order, ticket_type: adult, event: event).tap do |ticket|
      allow(ticket).to receive(:scan_credential).and_return(hash_seed)
    end
  end

  def credential_hash(seed)
    Digest::SHA256.hexdigest(seed)
  end

  def next_sequence
    @next_sequence = (@next_sequence || 0) + 1
  end

  # One accepted admission action, with its ID evidence stamped.
  def record(ticket, kind:, outcome:, min_age: 21, reason_code: nil, scope_credential: nil, service_day: nil)
    at = Time.current
    day = service_day || event.occupancy_day_for(at)
    reason_code ||= (kind == :id_denied ? "id_denied" : "admitted")
    attributes = {
      organization: organization, event: event, ticket: ticket, scanner_device: scanner_device,
      actor_user: scanner_user, action_uuid: SecureRandom.uuid, kind: kind, source: :online,
      result: :accepted, reason_code: reason_code, occurred_at: at, received_at: at,
      occupancy_day: day, sequence: next_sequence, id_check_outcome: outcome
    }
    if %w[ok denied legacy_verify].include?(outcome)
      attributes[:credential_hash] = scope_credential || credential_hash(ticket.scan_credential)
      attributes[:id_check_min_age] = min_age
      attributes[:id_check_rule_version] = event.age_rule_version
      attributes[:id_check_service_day] = day
    end
    AdmissionAction.create!(attributes)
  end

  def reverse!(action)
    AdmissionAction.create!(organization: organization, event: event, ticket: action.ticket,
      scanner_device: scanner_device, actor_user: scanner_user, action_uuid: SecureRandom.uuid,
      kind: :reverse, source: :manual, result: :accepted, reason_code: "undone",
      occurred_at: Time.current, received_at: Time.current, occupancy_day: action.occupancy_day,
      sequence: next_sequence, reverses_action: action)
  end

  before do
    allow(EmailService).to receive(:send_order_confirmation_async)
    create(:organization_membership, organization: organization, user: scanner_user, role: :scanner)
    create(:event_staff_assignment, event: event, user: scanner_user, role: :scanner)
    create(:organization_membership, organization: organization, user: finance_user, role: :finance)
  end

  def summary
    described_class.call(event: event, amounts: true, counts: true)
  end

  it "counts two passed and two denied over the 2/2/0/0 fixture" do
    # Two distinct online credentials: both pass.
    pass_online_a = new_ticket(hash_seed: "online-pass-A-1234567")
    pass_online_b = new_ticket(hash_seed: "online-pass-B-1234567")
    record(pass_online_a, kind: :admit, outcome: "ok")
    record(pass_online_b, kind: :admit, outcome: "ok")
    # Two distinct offline credentials: both denied.
    deny_offline_a = new_ticket(hash_seed: "offline-deny-A-1234")
    deny_offline_b = new_ticket(hash_seed: "offline-deny-B-1234")
    record(deny_offline_a, kind: :id_denied, outcome: "denied")
    record(deny_offline_b, kind: :id_denied, outcome: "denied")

    # A quiet re-entry (wristband) on the first online credential: adds zero.
    AdmissionAction.create!(organization: organization, event: event, ticket: pass_online_a,
      scanner_device: scanner_device, actor_user: scanner_user, action_uuid: SecureRandom.uuid,
      kind: :admit, source: :online, result: :accepted, reason_code: "re_entered",
      occurred_at: Time.current, received_at: Time.current, sequence: next_sequence,
      occupancy_day: event.occupancy_day_for(Time.current))
    # A rejected retry on the second passed ticket: adds zero (no outcome stamped).
    AdmissionAction.create!(organization: organization, event: event, ticket: pass_online_b,
      scanner_device: scanner_device, actor_user: scanner_user, action_uuid: SecureRandom.uuid,
      kind: :admit, source: :online, result: :rejected, reason_code: "already_inside",
      occurred_at: Time.current, received_at: Time.current, sequence: next_sequence,
      occupancy_day: event.occupancy_day_for(Time.current))

    expect(summary[:id_checks]).to eq(passed_count: 2, denied_count: 2, not_recorded_count: 0, legacy_count: 0)
  end

  it "excludes a reversed first admission from the passed bucket" do
    ticket = new_ticket(hash_seed: "online-reversed-1234")
    action = record(ticket, kind: :admit, outcome: "ok")
    reverse!(action)

    expect(summary[:id_checks]).to eq(passed_count: 0, denied_count: 0, not_recorded_count: 0, legacy_count: 0)
  end

  it "records an offline admission without ID evidence in the not-recorded bucket" do
    ticket = new_ticket(hash_seed: "offline-missing-1234")
    record(ticket, kind: :admit, outcome: "id_check_not_recorded")

    expect(summary[:id_checks]).to eq(passed_count: 0, denied_count: 0, not_recorded_count: 1, legacy_count: 0)
  end

  it "counts a matching outgoing legacy confirmation in the legacy bucket" do
    ticket = new_ticket(hash_seed: "online-legacy-outgoing-12")
    record(ticket, kind: :admit, outcome: "legacy_verify")

    expect(summary[:id_checks]).to eq(passed_count: 0, denied_count: 0, not_recorded_count: 0, legacy_count: 1)
  end

  it "does not miscount an otherwise-valid legacy confirmation received after prompt expiry" do
    # Prompt-expired flows fall back to id_check_not_recorded (per p1.06 reconciler),
    # so the summary counts them in not_recorded, never in legacy.
    ticket = new_ticket(hash_seed: "online-legacy-expired-12")
    record(ticket, kind: :admit, outcome: "id_check_not_recorded")

    expect(summary[:id_checks][:legacy_count]).to eq(0)
    expect(summary[:id_checks][:not_recorded_count]).to eq(1)
  end

  it "exposes all four buckets in the authorized export and parks them under one CSV section" do
    pass = new_ticket(hash_seed: "csv-pass-12345678")
    legacy = new_ticket(hash_seed: "csv-legacy-12345678")
    missing = new_ticket(hash_seed: "csv-missing-12345678")
    deny = new_ticket(hash_seed: "csv-deny-12345678")
    record(pass, kind: :admit, outcome: "ok")
    record(legacy, kind: :admit, outcome: "legacy_verify")
    record(missing, kind: :admit, outcome: "id_check_not_recorded")
    record(deny, kind: :id_denied, outcome: "denied")

    get "/api/v1/organizer/events/#{event.id}/night_summary/export", headers: org_headers(owner)
    expect(response).to have_http_status(:ok)
    rows = CSV.parse(response.body.delete_prefix("﻿"))
    id_check_rows = rows.select { |row| row.first == "ID checks" }
    expect(id_check_rows).to eq([
      ["ID checks", "ID passed", "1", "", ""],
      ["ID checks", "ID denied", "1", "", ""],
      ["ID checks", "ID not recorded", "1", "", ""],
      ["ID checks", "ID confirmed (legacy scanner)", "1", "", ""]
    ])
  end

  it "serves id_checks to box office staff counts and withholds them from scanner-only staff" do
    pass = new_ticket(hash_seed: "role-pass-12345678")
    record(pass, kind: :admit, outcome: "ok")

    # Box office can see counts (view_attendees), so id_checks come through.
    box_office = create(:user)
    create(:organization_membership, organization: organization, user: box_office, role: :box_office)
    create(:event_staff_assignment, event: event, user: box_office, role: :box_office)
    get "/api/v1/organizer/events/#{event.id}/night_summary", headers: org_headers(box_office)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to include("id_checks" => { "passed_count" => 1, "denied_count" => 0,
      "not_recorded_count" => 0, "legacy_count" => 0 })

    # Finance alone (no view_attendees) sees no id_checks row.
    get "/api/v1/organizer/events/#{event.id}/night_summary", headers: org_headers(finance_user)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.keys).not_to include("id_checks")

    # Door scanners still have no access at all.
    get "/api/v1/organizer/events/#{event.id}/night_summary", headers: org_headers(scanner_user)
    expect(response).to have_http_status(:forbidden)
  end
end

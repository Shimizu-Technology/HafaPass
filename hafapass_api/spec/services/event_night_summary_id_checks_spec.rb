# frozen_string_literal: true

require "rails_helper"
require "csv"

# Door-lead ID accounting for the night summary: passed, denied, not recorded
# and "ID confirmed (legacy scanner)". The scenarios below drive the real
# Admissions::Reconciler / LegacyIdPrompt / scanner endpoints so the buckets
# stay tied to what the scanner actually writes, not to synthetic rows.
RSpec.describe EventNightSummary, type: :request, post_rollout_scan_access: true do
  include ActiveSupport::Testing::TimeHelpers

  let(:at) { Time.iso8601("2027-04-19T22:00:00+10:00") }
  let(:profile) { create(:organizer_profile, :verified) }
  let(:organization) { profile.organization }
  let(:owner) { profile.user }
  let(:event) do
    create(:event, :published, organizer_profile: profile, organization: organization,
      starts_at: at, ends_at: at + 8.hours, timezone: "Pacific/Guam",
      age_restriction: :eighteen_plus, re_entry_mode: "exit_scan", box_office_locations: ["Door"])
  end
  let!(:ticket_type) { create(:ticket_type, event: event, name: "General", price_cents: 1700, quantity_available: 100) }
  let(:scanner_user) { create(:user, first_name: "Sam", last_name: "Reyes") }
  let(:finance_user) { create(:user, first_name: "Faye", last_name: "Lim") }
  let(:box_office_user) { create(:user, first_name: "Bo", last_name: "Cruz") }

  around { |example| travel_to(at) { example.run } }

  before do
    allow(EmailService).to receive(:send_order_confirmation_async)
    create(:organization_membership, organization: organization, user: scanner_user, role: :scanner)
    create(:event_staff_assignment, event: event, user: scanner_user, role: :scanner)
    create(:organization_membership, organization: organization, user: finance_user, role: :finance)
    create(:organization_membership, organization: organization, user: box_office_user, role: :box_office)
    create(:event_staff_assignment, event: event, user: box_office_user, role: :box_office)
  end

  def owner_headers
    auth_headers(owner).merge("X-Organization-Id" => organization.id.to_s)
  end

  def user_headers(user)
    auth_headers(user).merge("X-Organization-Id" => organization.id.to_s)
  end

  def new_ticket
    create(:ticket, event: event, order: create(:order, event: event), ticket_type: ticket_type)
  end

  def enroll(identifier)
    post "/api/v1/organizer/events/#{event.id}/scanner_devices", headers: owner_headers,
      params: { identifier: identifier, name: identifier }
    expect(response).to have_http_status(:created)
    ScannerDevice.find(response.parsed_body.fetch("id"))
  end

  def device_path(device)
    "/api/v1/organizer/events/#{event.id}/scanner_devices/#{device.id}"
  end

  def download(device)
    get "#{device_path(device)}/manifest", headers: owner_headers
    expect(response).to have_http_status(:ok)
    response.parsed_body
  end

  def wire_for(envelope, scanned_ticket:)
    entry = envelope.fetch("payload").fetch("tickets").find { |row| row.fetch("ticket_id") == scanned_ticket.id }
    { ticket_id: scanned_ticket.id, credential_hash: entry.fetch("credential_hash"),
      manifest_version: envelope.dig("payload", "version") }
  end

  def scope_for(envelope, ticket_record)
    envelope.dig("payload", "tickets").find { |row| row.fetch("ticket_id") == ticket_record.id }.fetch("id_check_scope")
  end

  def preview(device, wire, **extras)
    post "#{device_path(device)}/scan", headers: owner_headers, params: wire.merge(extras), as: :json
    expect(response).to have_http_status(:ok)
    response.parsed_body
  end

  def command(wire, sequence, **extras)
    wire.merge(action_uuid: SecureRandom.uuid, sequence: sequence, kind: "admit",
      source: wire.fetch(:source, "online"), occurred_at: Time.current.iso8601(6)).merge(extras)
  end

  def typed(scope, outcome = "ok")
    { id_check_capable: true, id_check: scope, id_check_outcome: outcome }
  end

  def sync(device, *actions)
    post "#{device_path(device)}/sync", headers: owner_headers, params: { actions: actions }, as: :json
    expect(response).to have_http_status(:ok)
    response.parsed_body.fetch("results")
  end

  def summary
    described_class.call(event: event, amounts: true, counts: true)
  end

  it "yields 2 passed, 2 denied, 0 not recorded, 0 legacy across one-pass-one-deny online and offline runs" do
    online_pass_ticket = new_ticket
    online_deny_ticket = new_ticket
    offline_pass_ticket = new_ticket
    offline_deny_ticket = new_ticket

    online_gate = enroll("Front online")
    offline_gate = enroll("Back offline")
    online_envelope = download(online_gate)
    offline_envelope = download(offline_gate)

    # Online: one admit (ok), one denial.
    online_admit_wire = wire_for(online_envelope, scanned_ticket: online_pass_ticket)
    online_deny_wire = wire_for(online_envelope, scanned_ticket: online_deny_ticket)
    online_admit = command(online_admit_wire, 1, source: "online",
      **typed(scope_for(online_envelope, online_pass_ticket)))
    online_denial = command(online_deny_wire, 2, source: "online", kind: "id_denied",
      **typed(scope_for(online_envelope, online_deny_ticket), "denied"))
    travel 1.second
    online_results = sync(online_gate, online_admit, online_denial)
    expect(online_results.pluck("id_check_outcome")).to eq(%w[ok denied])
    # Replay the same batch: no extra rows.
    expect(sync(online_gate, online_admit, online_denial)).to eq(online_results)

    # Offline: one admit (ok), one denial, both signed off the same manifest.
    offline_admit_wire = wire_for(offline_envelope, scanned_ticket: offline_pass_ticket)
    offline_deny_wire = wire_for(offline_envelope, scanned_ticket: offline_deny_ticket)
    offline_admit = command(offline_admit_wire, 1, source: "offline",
      manifest_digest: offline_envelope.fetch("digest"),
      **typed(scope_for(offline_envelope, offline_pass_ticket)))
    offline_denial = command(offline_deny_wire, 2, source: "offline", kind: "id_denied",
      manifest_digest: offline_envelope.fetch("digest"),
      **typed(scope_for(offline_envelope, offline_deny_ticket), "denied"))
    travel 1.second
    offline_results = sync(offline_gate, offline_admit, offline_denial)
    expect(offline_results.pluck("id_check_outcome")).to eq(%w[ok denied])
    # Replay again: still deduplicated.
    expect(sync(offline_gate, offline_admit, offline_denial)).to eq(offline_results)

    # Wristband re-entry on the online pass: covered, no outcome, adds zero.
    travel 1.second
    sync(online_gate, command(online_admit_wire, 3, kind: "exit", source: "online"))
    travel 1.second
    wristband_result = sync(online_gate, command(online_admit_wire, 4, source: "online")).sole
    expect(wristband_result).to include("reason_code" => "re_entered")
    expect(wristband_result["id_check_outcome"]).to be_nil

    expect(summary[:id_checks]).to eq(passed_count: 2, denied_count: 2, not_recorded_count: 0, legacy_count: 0)
    expect(summary[:check_ins][:re_entry_count]).to eq(1)
  end

  it "counts the fresh required check written on a same-day re-entry after a mid-day tightening to 21+" do
    pass_ticket = new_ticket
    device = enroll("Tightening")
    envelope = download(device)
    wire = wire_for(envelope, scanned_ticket: pass_ticket)
    scope = scope_for(envelope, pass_ticket)
    first = command(wire, 1, source: "online", **typed(scope))
    travel 1.second
    expect(sync(device, first).sole).to include("id_check_outcome" => "ok")
    travel 1.minute
    sync(device, command(wire, 2, kind: "exit", source: "online"))

    # Tighten to 21+ mid-day; re-entry requires a fresh ID check at the new rule.
    event.update!(age_restriction: :twenty_one_plus)
    tightened_envelope = download(device)
    tightened_wire = wire_for(tightened_envelope, scanned_ticket: pass_ticket)
    tightened_scope = scope_for(tightened_envelope, pass_ticket)
    travel 1.second
    re_entry = command(tightened_wire, 3, source: "online", **typed(tightened_scope))
    expect(sync(device, re_entry).sole).to include("reason_code" => "re_entered",
      "id_check_outcome" => "ok")

    # The first admit (min_age 18) and the tightened re-entry (min_age 21) are
    # distinct required checks on the same credential.
    expect(summary[:id_checks]).to eq(passed_count: 2, denied_count: 0, not_recorded_count: 0, legacy_count: 0)
  end

  it "keeps an undone admission out of the passed bucket while retaining the reversed action's evidence" do
    ticket = new_ticket
    device = enroll("Undo")
    envelope = download(device)
    wire = wire_for(envelope, scanned_ticket: ticket)
    scope = scope_for(envelope, ticket)
    admit = command(wire, 1, source: "online", **typed(scope))
    travel 1.second
    admitted = sync(device, admit).sole
    expect(admitted).to include("id_check_outcome" => "ok")

    reverse = { ticket_id: wire[:ticket_id], manifest_version: wire[:manifest_version],
      action_uuid: SecureRandom.uuid, sequence: 2, kind: "reverse",
      reverses_action_uuid: admit.fetch(:action_uuid), source: "online",
      occurred_at: Time.current.iso8601(6) }
    sync(device, reverse)

    reversed = AdmissionAction.find_by!(action_uuid: admit.fetch(:action_uuid))
    expect(reversed).to have_attributes(id_check_outcome: "ok",
      id_check_min_age: 18, id_check_service_day: event.occupancy_day_for(Time.current),
      id_check_rule_version: event.age_rule_version)
    expect(reversed.credential_hash).to be_present

    expect(summary[:id_checks]).to eq(passed_count: 0, denied_count: 0, not_recorded_count: 0, legacy_count: 0)
  end

  it "records an offline admission without recorded ID evidence in the not-recorded bucket" do
    ticket = new_ticket
    device = enroll("Offline missing")
    envelope = download(device)
    wire = wire_for(envelope, scanned_ticket: ticket)
    # An offline admission with an inapplicable service_day keeps the admit
    # (ticket let in) but strips the ID evidence to id_check_not_recorded.
    scope = scope_for(envelope, ticket)
    inapplicable = scope.merge("service_day" => "2026-01-01")
    travel 1.second
    admit = command(wire, 1, source: "offline", manifest_digest: envelope.fetch("digest"), **typed(inapplicable))
    expect(sync(device, admit).sole).to include("result" => "accepted",
      "id_check_outcome" => "id_check_not_recorded")

    expect(summary[:id_checks]).to eq(passed_count: 0, denied_count: 0, not_recorded_count: 1, legacy_count: 0)
  end

  it "counts a matching outgoing legacy confirmation in the legacy bucket" do
    ticket = new_ticket
    device = enroll("Outgoing legacy")
    envelope = download(device)
    wire = wire_for(envelope, scanned_ticket: ticket)
    preview(device, wire)
    expect(DoorIdPrompt.outstanding.count).to eq(1)
    travel 2.seconds
    confirmation = command(wire, 1, source: "online", confirmed: true, client_status: "locally_accepted",
      occurred_at: (at - 3.seconds).iso8601(6))
    expect(sync(device, confirmation).sole).to include("result" => "accepted",
      "id_check_outcome" => "legacy_verify")

    expect(summary[:id_checks]).to eq(passed_count: 0, denied_count: 0, not_recorded_count: 0, legacy_count: 1)
  end

  it "does not miscount an otherwise-valid outgoing legacy confirmation received after prompt expiry" do
    ticket = new_ticket
    device = enroll("Delayed legacy")
    envelope = download(device)
    wire = wire_for(envelope, scanned_ticket: ticket)
    preview(device, wire)
    original = DoorIdPrompt.outstanding.sole
    confirmation = command(wire, 1, source: "online", confirmed: true)

    travel 11.minutes
    preview(device, wire)
    expect(DoorIdPrompt.outstanding.sole.id).not_to eq(original.id)
    travel 1.second
    result = sync(device, confirmation).sole
    expect(result).to include("result" => "accepted", "id_check_outcome" => "id_check_not_recorded")

    # Expired prompt + stale confirmation lands in not_recorded, never legacy.
    expect(summary[:id_checks][:legacy_count]).to eq(0)
    expect(summary[:id_checks][:not_recorded_count]).to eq(1)
  end

  it "counts a prior denial and a later passing admission for the same credential as 1 passed and 1 denied" do
    ticket = new_ticket
    device = enroll("Denied then passed")
    envelope = download(device)
    wire = wire_for(envelope, scanned_ticket: ticket)
    scope = scope_for(envelope, ticket)
    deny = command(wire, 1, source: "online", kind: "id_denied", **typed(scope, "denied"))
    expect(sync(device, deny).sole).to include("kind" => "id_denied", "result" => "accepted")
    travel 1.minute
    admit = command(wire, 2, source: "online", **typed(scope))
    expect(sync(device, admit).sole).to include("id_check_outcome" => "ok")

    expect(summary[:id_checks]).to eq(passed_count: 1, denied_count: 1, not_recorded_count: 0, legacy_count: 0)
  end

  it "exposes all four buckets in the authorized export and parks them under one CSV section" do
    pass = new_ticket
    legacy = new_ticket
    missing = new_ticket
    deny = new_ticket
    device = enroll("Full house")
    envelope = download(device)

    pass_scope = scope_for(envelope, pass)
    travel 1.second
    sync(device, command(wire_for(envelope, scanned_ticket: pass), 1, source: "online", **typed(pass_scope)))

    legacy_wire = wire_for(envelope, scanned_ticket: legacy)
    preview(device, legacy_wire)
    travel 1.second
    sync(device, command(legacy_wire, 2, source: "online", confirmed: true, client_status: "locally_accepted",
      occurred_at: Time.current.iso8601(6)))

    missing_wire = wire_for(envelope, scanned_ticket: missing)
    missing_scope = scope_for(envelope, missing).merge("service_day" => "2026-01-01")
    travel 1.second
    sync(device, command(missing_wire, 3, source: "offline", manifest_digest: envelope.fetch("digest"),
      **typed(missing_scope)))

    deny_scope = scope_for(envelope, deny)
    travel 1.second
    sync(device, command(wire_for(envelope, scanned_ticket: deny), 4, source: "online", kind: "id_denied",
      **typed(deny_scope, "denied")))

    get "/api/v1/organizer/events/#{event.id}/night_summary/export", headers: owner_headers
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

  it "serves id_checks to box office staff counts, hides them from finance-only, and 403s the scanner" do
    ticket = new_ticket
    device = enroll("Role gate")
    envelope = download(device)
    scope = scope_for(envelope, ticket)
    travel 1.second
    sync(device, command(wire_for(envelope, scanned_ticket: ticket), 1, source: "online", **typed(scope)))

    get "/api/v1/organizer/events/#{event.id}/night_summary", headers: user_headers(box_office_user)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to include("id_checks" => { "passed_count" => 1, "denied_count" => 0,
      "not_recorded_count" => 0, "legacy_count" => 0 })

    get "/api/v1/organizer/events/#{event.id}/night_summary", headers: user_headers(finance_user)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.keys).not_to include("id_checks")

    get "/api/v1/organizer/events/#{event.id}/night_summary", headers: user_headers(scanner_user)
    expect(response).to have_http_status(:forbidden)
  end

  it "withholds the ID checks CSV rows from finance-only exports and 403s a scanner-only user" do
    ticket = new_ticket
    device = enroll("Role gate export")
    envelope = download(device)
    scope = scope_for(envelope, ticket)
    travel 1.second
    sync(device, command(wire_for(envelope, scanned_ticket: ticket), 1, source: "online", **typed(scope)))

    get "/api/v1/organizer/events/#{event.id}/night_summary/export", headers: user_headers(finance_user)
    expect(response).to have_http_status(:ok)
    rows = CSV.parse(response.body.delete_prefix("﻿"))
    expect(rows.none? { |row| row.first == "ID checks" }).to be(true)
    expect(rows.any? { |row| row.first == "Payout" }).to be(true)

    get "/api/v1/organizer/events/#{event.id}/night_summary/export", headers: user_headers(scanner_user)
    expect(response).to have_http_status(:forbidden)
  end

  it "rolls pass-child ID checks up to the pass-selling event's summary" do
    selling_event = create(:event, :published, organizer_profile: profile, organization: organization,
      starts_at: at, ends_at: at + 36.hours, timezone: "Pacific/Guam")
    pass_type = create(:ticket_type, event: selling_event, is_pass: true, name: "Weekend pass",
      price_cents: 3000, quantity_available: 20)
    TicketTypeIncludedEvent.create!(ticket_type: pass_type, included_event: event, position: 0)
    order = create(:order, event: selling_event)
    parent = create(:ticket, order: order, event: selling_event, ticket_type: pass_type)
    children = Passes::Issuance.call(order: order, parent_ticket: parent)
    child = children.find { |row| row.event_id == event.id }

    device = enroll("Pass child")
    envelope = download(device)
    wire = wire_for(envelope, scanned_ticket: child)
    scope = scope_for(envelope, child)
    travel 1.second
    expect(sync(device, command(wire, 1, source: "online", **typed(scope))).sole).to include(
      "id_check_outcome" => "ok")

    night_summary = described_class.call(event: event, amounts: false, counts: true)
    selling_summary = described_class.call(event: selling_event, amounts: false, counts: true)

    expect(night_summary[:id_checks]).to eq(passed_count: 1, denied_count: 0, not_recorded_count: 0, legacy_count: 0)
    expect(selling_summary[:id_checks]).to eq(passed_count: 1, denied_count: 0, not_recorded_count: 0, legacy_count: 0)
    expect(selling_summary[:check_ins]).to include(admitted_count: 1)
  end

  it "counts a scanner lead's admitting override as a passed required check" do
    ticket = new_ticket
    device = enroll("Lead override")
    envelope = download(device)
    wire = wire_for(envelope, scanned_ticket: ticket)
    scope = scope_for(envelope, ticket)

    # The first typed attempt without an ID outcome is refused for verification.
    scan_response = preview(device, wire, id_check_capable: true)
    expect(scan_response).to include("status" => "verification_required")

    endpoint = "/api/v1/organizer/events/#{event.id}/admissions/override"
    request_params = { ticket_id: ticket.id, scanner_device_id: device.id, reason: "Door lead checked the guest",
      override_action: "admit", action_uuid: SecureRandom.uuid }
    post endpoint, headers: owner_headers, params: request_params, as: :json
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body).to include("reason_code" => "verification_required")
    expect(summary[:id_checks]).to eq(passed_count: 0, denied_count: 0, not_recorded_count: 0, legacy_count: 0)

    post endpoint, headers: owner_headers, params: request_params.merge(typed(scope)), as: :json
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("action", "reason_code")).to eq("lead_override_admitted")
    expect(AdmissionAction.kind_override.sole).to have_attributes(id_check_outcome: "ok", source: "manual")

    # An identical retry replays the same action and adds nothing.
    post endpoint, headers: owner_headers, params: request_params.merge(typed(scope)), as: :json
    expect(response).to have_http_status(:ok)

    expect(summary[:id_checks]).to eq(passed_count: 1, denied_count: 0, not_recorded_count: 0, legacy_count: 0)
  end

  it "adds zero for an offline covered re-entry that re-stamps ok" do
    ticket = new_ticket
    device = enroll("Offline covered")
    envelope = download(device)
    wire = wire_for(envelope, scanned_ticket: ticket)
    scope = scope_for(envelope, ticket)
    travel 1.second
    expect(sync(device, command(wire, 1, source: "online", **typed(scope))).sole).to include("id_check_outcome" => "ok")
    travel 2.seconds
    expect(sync(device, command(wire, 2, kind: "exit", source: "online")).sole).to include("reason_code" => "exited")

    cached = download(device)
    cached_wire = wire_for(cached, scanned_ticket: ticket)
    travel 2.seconds
    re_entry = command(cached_wire, 3, source: "offline", manifest_digest: cached.fetch("digest"),
      **typed(scope_for(cached, ticket)))
    receipt = sync(device, re_entry).sole
    expect(receipt).to include("result" => "accepted", "reason_code" => "re_entered", "id_check_outcome" => "ok")
    expect(AdmissionAction.kind_admit.result_accepted.where(ticket: ticket).count).to eq(2)

    expect(summary[:id_checks]).to eq(passed_count: 1, denied_count: 0, not_recorded_count: 0, legacy_count: 0)
  end

  it "keeps unrecorded checks on separate service days apart while same-day repeats collapse" do
    ticket = new_ticket
    first_day = event.occupancy_day_for(Time.current)
    record_unrecorded = lambda do |day|
      AdmissionAction.create!(organization: organization, event: event, ticket: ticket,
        actor_user: owner, action_uuid: SecureRandom.uuid, kind: :admit, source: :manual, result: :accepted,
        reason_code: "admitted", occurred_at: Time.current, received_at: Time.current,
        occupancy_day: day, id_check_outcome: "id_check_not_recorded")
    end

    2.times { record_unrecorded.call(first_day) }
    expect(summary[:id_checks][:not_recorded_count]).to eq(1)

    record_unrecorded.call(first_day + 1)
    expect(summary[:id_checks][:not_recorded_count]).to eq(2)
  end
end

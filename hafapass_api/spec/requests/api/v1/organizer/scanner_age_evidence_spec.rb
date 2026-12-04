# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Scanner ID evidence", type: :request, post_rollout_scan_access: true do
  include ActiveSupport::Testing::TimeHelpers

  let(:at) { Time.iso8601("2027-04-19T22:00:00+10:00") }
  let(:profile) { create(:organizer_profile) }
  let(:event) { create(:event, :published, organizer_profile: profile, starts_at: at, ends_at: at + 8.hours,
    timezone: "Pacific/Guam", age_restriction: :eighteen_plus, re_entry_mode: "exit_scan") }
  let(:owner) { profile.user }
  let(:headers) { auth_headers(owner).merge("X-Organization-Id" => event.organization_id.to_s) }
  let(:type) { create(:ticket_type, event: event, door_alert_label: "GATE A") }
  let(:ticket) { create(:ticket, event: event, order: create(:order, event: event), ticket_type: type) }

  around { |example| travel_to(at) { example.run } }

  def enroll(identifier, event_record: event)
    post "/api/v1/organizer/events/#{event_record.id}/scanner_devices", headers: headers,
      params: { identifier: identifier, name: identifier }
    expect(response).to have_http_status(:created)
    ScannerDevice.find(response.parsed_body.fetch("id"))
  end

  def path(device)
    "/api/v1/organizer/events/#{device.event_id}/scanner_devices/#{device.id}"
  end

  def download(device)
    get "#{path(device)}/manifest", headers: headers
    expect(response).to have_http_status(:ok)
    response.parsed_body
  end

  def wire_for(envelope, scanned_ticket: ticket)
    entry = envelope.fetch("payload").fetch("tickets").find { |row| row.fetch("ticket_id") == scanned_ticket.id }
    { ticket_id: scanned_ticket.id, credential_hash: entry.fetch("credential_hash"),
      manifest_version: envelope.dig("payload", "version") }
  end

  def preview(device, wire, **extras)
    post "#{path(device)}/scan", headers: headers, params: wire.merge(extras), as: :json
    expect(response).to have_http_status(:ok)
    response.parsed_body
  end

  def command(wire, sequence, **extras)
    wire.merge(action_uuid: SecureRandom.uuid, sequence: sequence, kind: "admit", source: wire.fetch(:source, "online"),
      occurred_at: Time.current.iso8601(6)).merge(extras)
  end

  def sync(device, *actions)
    post "#{path(device)}/sync", headers: headers, params: { actions: actions }, as: :json
    expect(response).to have_http_status(:ok)
    response.parsed_body.fetch("results")
  end

  def typed(scope, outcome = "ok")
    { id_check_capable: true, id_check: scope, id_check_outcome: outcome }
  end

  it "shows the age check only on the restricted admission night of a mixed-night pass" do
    selling_event = create(:event, :published, organizer_profile: profile, starts_at: at, ends_at: at + 36.hours)
    all_ages_event = create(:event, :published, organizer_profile: profile, starts_at: at + 1.day, ends_at: at + 31.hours)
    pass_type = create(:ticket_type, event: selling_event)
    TicketTypeIncludedEvent.create!(ticket_type: pass_type, included_event: event, position: 0)
    TicketTypeIncludedEvent.create!(ticket_type: pass_type, included_event: all_ages_event, position: 1)
    order = create(:order, event: selling_event)
    parent = create(:ticket, order: order, event: selling_event, ticket_type: pass_type)
    children = Passes::Issuance.call(order: order, parent_ticket: parent)
    restricted = children.find { |child| child.event_id == event.id }
    all_ages = children.find { |child| child.event_id == all_ages_event.id }

    [[event, restricted, "verification_required"], [all_ages_event, all_ages, "ready"]].each do |night, child, status|
      scanner = enroll("night-#{night.id}", event_record: night)
      envelope = download(scanner)
      expect(envelope.fetch("payload")).to include("schema_version" => 2, "age_rule_format" => 1, "age_rule_revision" => 1)
      expect(preview(scanner, wire_for(envelope, scanned_ticket: child), id_check_capable: true)).to include("status" => status)
    end
  end

  it "honors the outgoing preview then confirm wire flow on first admit and age-tightened same-day re-entry" do
    ticket
    device = enroll("Outgoing")
    wire = wire_for(download(device))
    hold = preview(device, wire)
    expect(hold).to include("status" => "verification_required", "re_entry" => false)
    expect(hold.fetch("ticket")).to include("door_check_mode" => "verify", "door_alert_label" => "CHECK ID · 18+ · GATE A",
      "stored_door_check_mode" => "instant")
    prompt = DoorIdPrompt.sole
    expect(prompt.expires_at).to eq(prompt.issued_at + 10.minutes)

    travel 1.second
    first = command(wire, 1, confirmed: true)
    expect(sync(device, first).sole).to include("result" => "accepted", "id_check_outcome" => "legacy_verify")
    expect(sync(device, first).sole).to include("id_check_outcome" => "legacy_verify")
    expect(prompt.reload.admission_action.action_uuid).to eq(first[:action_uuid])

    travel 1.minute
    expect(sync(device, command(wire, 2, kind: "exit")).sole).to include("reason_code" => "exited")
    event.update!(age_restriction: :twenty_one_plus)
    tightened = preview(device, wire)
    expect(tightened).to include("status" => "verification_required", "re_entry" => false, "re_entry_number" => 1)
    expect(tightened.dig("ticket", "door_alert_label")).to start_with("CHECK ID · 21+")

    travel 1.second
    expect(sync(device, command(wire, 3, confirmed: true)).sole).to include(
      "reason_code" => "re_entered", "id_check_outcome" => "legacy_verify")
    expect(ticket.reload.re_entry_count).to eq(1)
  end

  it "accepts an expired confirmation as missing even if a fresh prompt was issued before sync" do
    ticket
    device = enroll("Delayed")
    wire = wire_for(download(device))
    preview(device, wire)
    original = DoorIdPrompt.sole
    travel 3.seconds
    preview(device, wire)
    expect(DoorIdPrompt.sole).to have_attributes(id: original.id, expires_at: original.expires_at)
    queued = command(wire, 1, confirmed: true)

    travel 10.minutes
    preview(device, wire)
    expect(DoorIdPrompt.sole.id).not_to eq(original.id)
    result = sync(device, queued).sole
    expect(result).to include("result" => "accepted", "id_check_outcome" => "id_check_not_recorded")
    expect(sync(device, queued)).to eq([result])
    expect(DoorIdPrompt.sole.consumed_at).to be_nil
    expect(ticket.admission_actions.result_accepted.count).to eq(1)
  end

  it "can issue and consume a replacement after expiry, within the exact inclusive single-session interval" do
    final_instant = event.single_session_occupancy_window.end
    travel_to(final_instant - 30.minutes)
    ticket
    device = enroll("Single session")
    wire = wire_for(download(device))
    preview(device, wire)
    travel_to(final_instant - 1.second)
    preview(device, wire)
    replacement = DoorIdPrompt.sole
    expect(replacement.expires_at).to eq(final_instant + Rational(1, 1_000_000))
    travel_to(final_instant)
    expect(sync(device, command(wire, 1, confirmed: true)).sole["id_check_outcome"]).to eq("legacy_verify")
    expect(replacement.reload.consumed_at).to eq(final_instant)
  end

  it "caps a standard day at an earlier transition into a differently dated single session" do
    event.update!(starts_at: Time.iso8601("2027-04-20T10:00:00+10:00"), ends_at: Time.iso8601("2027-04-20T12:00:00+10:00"),
      doors_open_at: Time.iso8601("2027-04-20T09:30:00+10:00"))
    boundary = event.single_session_occupancy_window.begin
    travel_to(boundary - 3.seconds)
    ticket
    device = enroll("Before open")
    wire = wire_for(download(device))
    preview(device, wire)
    expect(DoorIdPrompt.sole.expires_at).to eq(boundary)
    expect(event.occupancy_day_for(boundary - 1.second)).not_to eq(event.occupancy_day_for(boundary))
  end

  %i[device credential rule day].each do |different|
    it "does not credit a confirmation from a different #{different}" do
      event.update!(ends_at: at + 36.hours) if different == :day
      travel_to(Time.iso8601("2027-04-20T04:59:58+10:00")) if different == :day
      ticket
      device = enroll("Original")
      wire = wire_for(download(device))
      preview(device, wire)
      original = DoorIdPrompt.sole
      case different
      when :device
        device = enroll("Other")
        wire = wire_for(download(device))
      when :credential
        ticket.rotate_scan_credential!
        wire = wire_for(download(device))
      when :rule
        event.update!(age_restriction: :twenty_one_plus)
      when :day
        travel 4.seconds
      end
      expect(sync(device, command(wire, 1, confirmed: true)).sole).to include(
        "result" => "accepted", "id_check_outcome" => "id_check_not_recorded")
      expect(DoorIdPrompt.where(id: original.id).where.not(consumed_at: nil)).to be_empty
    end
  end

  it "does not create an age prompt for waiver-only verification" do
    event.update!(age_restriction: :all_ages)
    create(:event_waiver, event: event, required: true, active: true)
    ticket
    device = enroll("Waiver")
    wire = wire_for(download(device))
    expect(preview(device, wire)).to include("status" => "verification_required")
    expect(DoorIdPrompt.count).to eq(0)
    result = sync(device, command(wire, 1, confirmed: true)).sole
    expect(result).to include("result" => "accepted")
    expect(result).not_to have_key("id_check_outcome")
    expect(result.dig("details", "waiver_verified_at_door")).to be(true)
  end

  it "rejects missing or inapplicable typed evidence, appends denial, signs coverage and excludes Undo" do
    ticket
    device = enroll("Typed")
    wire = wire_for(download(device))
    scope = preview(device, wire, id_check_capable: true).dig("ticket", "id_check_scope")
    expect(DoorIdPrompt.count).to eq(0)
    wrong_scopes = [nil, scope.merge("credential_hash" => "b" * 64), scope.merge("min_age" => 21),
      scope.merge("rule_version" => 2), scope.merge("service_day" => "2027-04-18")]
    wrong = wrong_scopes.each_with_index.map do |bad_scope, index|
      command(wire, index + 1, confirmed: true, **(bad_scope ? typed(bad_scope) : { id_check_capable: true }))
    end
    expect(sync(device, *wrong)).to all(include("result" => "rejected", "reason_code" => "verification_required"))
    expect(ticket.reload).to be_issued
    denied = command(wire, 6, kind: "id_denied", **typed(scope, "denied"))
    expect(sync(device, denied).sole).to include("kind" => "id_denied", "result" => "accepted")
    expect(ticket.reload).to be_issued
    expect(preview(device, wire, id_check_capable: true).dig("ticket", "last_id_denial")).to include("occurred_at" => denied[:occurred_at])

    admit = command(wire, 7, **typed(scope))
    result = sync(device, admit).sole
    expect(result).to include("id_check_outcome" => "ok")
    expect(sync(device, admit)).to eq([result])
    post "#{path(device)}/sync", headers: headers, params: { actions: [admit.merge(id_check: scope.merge("min_age" => 21))] }, as: :json
    expect(response).to have_http_status(:unprocessable_content)

    signed = download(device).dig("payload", "tickets").sole
    expect(signed.fetch("id_check_coverage")).to include(scope.merge("outcome" => "ok"))
    expect(sync(device, command(wire, 8, kind: "exit")).sole).to include("reason_code" => "exited")
    wristband = preview(device, wire, id_check_capable: true)
    expect(wristband).to include("status" => "ready", "re_entry" => true)
    expect(wristband.dig("ticket", "id_check_covered")).to be(true)
    expect(sync(device, command(wire, 9, id_check_capable: true)).sole).to include("reason_code" => "re_entered")
    expect(ticket.reload.re_entry_count).to eq(1)
    undo = command(wire.except(:ticket_id, :credential_hash), 10, kind: "reverse", reverses_action_uuid: admit.fetch(:action_uuid))
    expect(sync(device, undo).sole).to include("reason_code" => "admission_reversed")
    signed = download(device).dig("payload", "tickets").sole
    expect(signed).not_to have_key("id_check_coverage")
    expect(signed).to have_key("last_id_denial")
    expect(AdmissionAction.find_by!(action_uuid: admit.fetch(:action_uuid)).id_check_outcome).to eq("ok")
  end

  it "keeps old denial history private to its scanned credential after rotation" do
    ticket
    device = enroll("Rotated after denial")
    wire = wire_for(download(device))
    scope = preview(device, wire, id_check_capable: true).dig("ticket", "id_check_scope")
    denied = command(wire, 1, kind: "id_denied", **typed(scope, "denied"))
    expect(sync(device, denied).sole).to include("kind" => "id_denied", "result" => "accepted")

    ticket.rotate_scan_credential!
    envelope = download(device)
    expect(envelope.dig("payload", "tickets").sole).not_to have_key("last_id_denial")
    expect(preview(device, wire_for(envelope), id_check_capable: true).fetch("ticket")).not_to have_key("last_id_denial")
    expect(ticket.admission_actions.kind_id_denied.sole.credential_hash).to eq(scope.fetch("credential_hash"))
  end

  it "records four distinct online and offline outcomes, with no extra rows on replay" do
    first_gate = enroll("Typed Front")
    other_gate = enroll("Typed Rear")
    targets = [ticket] + 3.times.map { create(:ticket, event: event, order: create(:order, event: event), ticket_type: type) }
    first_list = download(first_gate)
    second_list = download(other_gate)
    targets.each_slice(2).with_index do |pair, index|
      scanner, envelope = index.zero? ? [first_gate, first_list] : [other_gate, second_list]
      source = index.zero? ? "online" : "offline"
      inputs = pair.each_with_index.map do |target, position|
        wire = wire_for(envelope, scanned_ticket: target)
        scope = envelope.dig("payload", "tickets").find { |row| row.fetch("ticket_id") == target.id }.fetch("id_check_scope")
        command(wire, position + 1, source: source, manifest_digest: envelope.fetch("digest"),
          kind: position.zero? ? "admit" : "id_denied", **typed(scope, position.zero? ? "ok" : "denied"))
      end
      travel 1.second
      result = sync(scanner, *inputs)
      expect(result.pluck("id_check_outcome")).to eq(%w[ok denied])
      expect(sync(scanner, *inputs)).to eq(result)
    end

    expect(event.admission_actions.result_accepted.group(:id_check_outcome).count).to eq("ok" => 2, "denied" => 2)
    expect(targets.map { |target| target.reload.checked_in? }).to eq([true, false, true, false])
  end

  it "keeps a valid offline admit with inapplicable proof while rejecting an unattributable denial" do
    ticket
    device = enroll("Wrong signed evidence")
    envelope = download(device)
    wire = wire_for(envelope)
    scope = envelope.dig("payload", "tickets").sole.fetch("id_check_scope")
    travel 2.seconds
    wrong = scope.merge("service_day" => "2027-04-18")
    denial = command(wire, 1, kind: "id_denied", source: "offline", manifest_digest: envelope.fetch("digest"), **typed(wrong, "denied"))
    expect(sync(device, denial).sole).to include("kind" => "id_denied", "result" => "rejected", "reason_code" => "verification_required")
    expect(ticket.reload).to be_issued
    wrong_list = command(wire, 2, source: "offline", manifest_digest: "0" * 64, **typed(scope))
    expect(sync(device, wrong_list).sole).to include("result" => "rejected", "reason_code" => "manifest_not_active")
    admit = command(wire, 3, source: "offline", manifest_digest: envelope.fetch("digest"), **typed(wrong))
    expect(sync(device, admit).sole).to include("result" => "accepted", "id_check_outcome" => "id_check_not_recorded")
    expect(ticket.reload).to be_checked_in
    expect(ticket.admission_actions.kind_id_denied).to be_empty
  end

  it "requires current locked evidence on direct admission" do
    expect { ticket.check_in!(actor: owner) }.to raise_error(Admissions::IdEvidence::VerificationRequired)
    expect(ticket.reload).to be_issued
    scope = Admissions::IdEvidence.scope(ticket, event: event, at: Time.current)
    ticket.check_in!(actor: owner, id_evidence: typed(scope))
    expect(ticket.admission_actions.sole).to have_attributes(id_check_outcome: "ok", credential_hash: scope.fetch("credential_hash"))
  end

  it "records a manual override against the locked credential and compares submitted evidence on retry" do
    device = enroll("Lead")
    endpoint = "/api/v1/organizer/events/#{event.id}/admissions/override"
    params = { ticket_id: ticket.id, scanner_device_id: device.id, reason: "Door lead reviewed the guest ID",
      override_action: "admit", action_uuid: SecureRandom.uuid }
    post endpoint, headers: headers, params: params, as: :json
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body.fetch("reason_code")).to eq("verification_required")
    scope = response.parsed_body.fetch("id_check_scope")
    expect(ticket.reload).to be_issued
    params = params.merge(typed(scope))
    twice = -> { post endpoint, headers: headers, params: params, as: :json }
    twice.call
    expect(response).to have_http_status(:ok)
    action = AdmissionAction.sole
    expect(action).to have_attributes(credential_hash: Digest::SHA256.hexdigest(ticket.scan_credential),
      id_check_outcome: "ok", id_check_min_age: 18, id_check_rule_version: 1)
    expect { twice.call }.not_to change(AdmissionAction, :count)
    expect(response).to have_http_status(:ok)
    post endpoint, headers: headers, params: params.except(:id_check), as: :json
    expect(response).to have_http_status(:unprocessable_content)
    expect(AdmissionAction.sole).to eq(action)
  end

  it "recovers an expired phone's denial and admission at their original signed rule once" do
    staff = create(:user)
    create(:organization_membership, organization: event.organization, user: staff, role: :scanner, expires_at: at + 1.minute)
    create(:event_staff_assignment, event: event, user: staff, role: :scanner, expires_at: at + 1.minute)
    scanner_headers = auth_headers(staff).merge("X-Organization-Id" => event.organization_id.to_s)
    ticket
    post "/api/v1/organizer/events/#{event.id}/scanner_devices", headers: scanner_headers, params: { identifier: "Offline", name: "Offline" }
    expect(response).to have_http_status(:created)
    device = ScannerDevice.find(response.parsed_body.fetch("id"))
    get "#{path(device)}/manifest", headers: scanner_headers
    envelope = response.parsed_body
    wire = wire_for(envelope).merge(source: "offline", manifest_digest: envelope.fetch("digest"))
    scope = envelope.dig("payload", "tickets").sole.fetch("id_check_scope")
    travel 5.seconds
    denied = command(wire, 1, kind: "id_denied", **typed(scope, "denied"))
    travel 5.seconds
    admitted = command(wire, 2, **typed(scope))
    event.update!(age_restriction: :twenty_one_plus)
    travel 2.minutes
    expect(device.reload).not_to be_effective
    params = { actions: [denied, admitted], reason: "Compared paper gate log against the original device journal",
      window_start: at.iso8601, window_end: (at + 20.seconds).iso8601 }
    post "#{path(device)}/recover", headers: headers, params: params, as: :json
    expect(response).to have_http_status(:ok)
    receipts = response.parsed_body.fetch("results")
    expect(receipts.pluck("kind", "id_check_outcome")).to eq([%w[id_denied denied], %w[admit ok]])
    expect(ticket.reload).to have_attributes(occupancy_state: "inside", re_entry_count: 0)
    expect(ticket.admission_actions.order(:sequence).pluck(:id_check_min_age, :id_check_rule_version)).to eq([[18, 1], [18, 1]])
    expect do
      post "#{path(device)}/recover", headers: headers, params: params, as: :json
    end.not_to change(AdmissionAction, :count)
    expect(response.parsed_body.fetch("results")).to eq(receipts)
    post "#{path(device)}/recover", headers: headers,
      params: params.merge(actions: [denied, admitted.merge(manifest_digest: "0" * 64)]), as: :json
    expect(response).to have_http_status(:unprocessable_content)
    expect(ticket.admission_actions.count).to eq(2)
  end
end

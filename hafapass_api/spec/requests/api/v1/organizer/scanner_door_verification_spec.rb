# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Scanner door verification", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:profile) { create(:organizer_profile) }
  let(:event) { create(:event, :published, organizer_profile: profile) }
  let(:owner) { profile.user }
  let(:headers) { auth_headers(owner).merge("X-Organization-Id" => event.organization_id.to_s) }
  let(:device) { create(:scanner_device, organization: event.organization, event: event, user: owner) }
  let(:base) { "/api/v1/organizer/events/#{event.id}/scanner_devices/#{device.id}" }
  let(:type) { create(:ticket_type, event: event, name: "Alumni") }
  let(:order) { create(:order, event: event, buyer_name: "Pat Cruz") }
  let!(:ticket) { create(:ticket, event: event, order: order, ticket_type: type, attendee_name: "Maria Cruz") }

  def prepare
    get "#{base}/manifest", headers: headers
    expect(response).to have_http_status(:ok)
    payload = response.parsed_body.fetch("payload")
    @scan = { ticket_id: ticket.id, manifest_version: payload.fetch("version"),
      credential_hash: payload.fetch("tickets").sole.fetch("credential_hash") }
  end

  def scan(**changes)
    post "#{base}/scan", params: @scan.merge(changes), headers: headers, as: :json
    expect(response).to have_http_status(:ok)
    response.parsed_body
  end

  def sync(sequence: 1, source: "online", **changes)
    action = @scan.merge(action_uuid: "door-#{sequence}", kind: "admit", source: source, sequence: sequence,
      occurred_at: Time.current.iso8601(6)).merge(changes)
    post "#{base}/sync", params: { actions: [action] }, headers: headers, as: :json
    expect(response).to have_http_status(:ok)
    response.parsed_body.fetch("results").sole
  end

  it "admits instant tickets in the normal scan flow and returns the door payload" do
    prepare
    expect(scan).to include("status" => "ready", "verification_required" => false)
    result = sync
    expect(result).to include("result" => "accepted", "reason_code" => "admitted")
    expect(result.fetch("ticket")).to include("attendee_name" => "Maria Cruz", "ticket_type_name" => "Alumni",
      "door_check_mode" => "instant", "door_fields" => [], "door_alert_label" => nil, "door_instructions" => nil)
    expect(result.fetch("ticket")).not_to have_key("buyer_name")
    expect(ticket.reload).to be_checked_in
  end

  %i[organizer admin].each do |role|
    context "with a #{role} on a classified event during flag-off" do
      let(:owner) { role == :admin ? create(:user, :admin) : profile.user }

      it "preserves authorized history and refuses queued mutations, lease renewal and historical recovery" do
        allow(RegistrationClassification).to receive(:enabled?).and_return(false)
        series = create(:event_series, organization: event.organization)
        # Legacy series roles existed before setup started assigning a durable identity.
        EventSeriesMembership.create!(event: event, event_series: series, role: :regular_night, position: 0)
        membership = series.event_series_memberships.sole
        membership.update_columns(role: :registration)
        expect(event.reload).not_to be_registration_without_door
        prepare
        expect(sync).to include("result" => "accepted")
        before_doorless = device.reload.attributes.slice("authorization_expires_at", "last_sequence", "last_synced_at")

        event.update_columns(external_id: SecureRandom.uuid, doors_open_at: nil)
        expect(event.reload).to be_registration_without_door
        expect(event.ticket_types.where(kind: "registration")).not_to exist

        get "#{base}/manifest", headers: headers
        expect(response).to have_http_status(:forbidden)

        post base.delete_suffix("/#{device.id}"), params: { identifier: device.identifier, name: "Renewed gate" },
          headers: headers, as: :json
        expect(response).to have_http_status(:unprocessable_content)

        action = @scan.merge(action_uuid: "queued-doorless", sequence: 2, kind: "admit", source: "offline",
          occurred_at: 30.seconds.ago.iso8601(6))
        post "#{base}/sync", params: { actions: [action] }, headers: headers, as: :json
        expect(response).to have_http_status(:unprocessable_content)

        post "#{base}/recover", params: { actions: [action], window_start: 1.minute.ago.iso8601(6),
          window_end: Time.current.iso8601(6), reason: "Reviewed historical door journal" }, headers: headers, as: :json
        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body.fetch("error")).to include("authority is required")
        expect(AdmissionAction.where(event: event).pluck(:action_uuid)).to eq(["door-1"])
        expect(device.reload.attributes.slice(*before_doorless.keys)).to eq(before_doorless)

        admissions = "/api/v1/organizer/events/#{event.id}/admissions"
        get admissions, headers: headers
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body.fetch("recent_actions").sole.fetch("action_uuid")).to eq("door-1")
        expect(response.parsed_body.fetch("permissions")).to include("can_recover" => false, "can_reverse" => false)

        get "#{admissions}/door_list", headers: headers
        expect(response).to have_http_status(:ok)
        expect(response.media_type).to eq("application/pdf")
      end
    end
  end

  {
    "before cutoff initialization" => nil,
    "during the grace window" => 10.minutes,
    "after the cutoff" => -10.minutes
  }.each do |rollout_phase, cutoff_offset|
    it "admits a previewed online scan #{rollout_phase}" do
      live_at = Time.current.change(usec: 0) + 2.minutes
      travel_to(live_at - 1.minute) { prepare }
      ScannerDevice.where(id: device.id).update_all(authorization_started_at: nil)
      event.organization.organization_memberships.where(user: owner).update_all(scan_access_started_at: nil)
      if cutoff_offset
        cutoff = live_at + cutoff_offset
        SiteSetting.instance.update!(scan_access_tracking_started_at: cutoff)
        travel_to(live_at - 30.seconds) { Admissions::ScanAccessBackfill.call }
        expect(SiteSetting.pick(:scan_access_tracking_started_at)).to eq(cutoff)
      else
        expect(SiteSetting.pick(:scan_access_tracking_started_at)).to be_nil
      end

      travel_to(live_at) do
        expect(scan).to include("status" => "ready")
        expect(AdmissionAction.where(scanner_device: device)).not_to exist
      end
      travel_to(live_at + 3.seconds) do
        expect(sync(occurred_at: (live_at + 1.second).iso8601(6))).to include("result" => "accepted", "reason_code" => "admitted")
      end
      expect(ticket.reload).to be_checked_in
    end
  end

  context "with a newly authorized volunteer" do
    let(:volunteer) { create(:user) }
    let(:headers) { auth_headers(volunteer).merge("X-Organization-Id" => event.organization_id.to_s) }
    let(:device) { Admissions::DeviceRegistrar.call(event: event, user: volunteer, identifier: "slow-phone", name: "Gate") }

    it "uses server receipt when the phone clock is behind the join, device registration and manifest" do
      server_time = Time.current.change(usec: 0) + 1.minute
      travel_to(server_time)
      profile.update!(verification_status: :verified)
      _link, token = ScannerInvites::Manager.create!(event: event, actor: owner)
      ScannerInvites::Manager.join!(token: token, user: volunteer)
      prepare
      expect(scan).to include("status" => "ready")
      expect(SiteSetting.pick(:scan_access_tracking_started_at)).to be_nil

      travel 2.seconds
      phone_time = (Time.current - 30.seconds).iso8601(6)
      expect(sync(occurred_at: phone_time)).to include("result" => "accepted", "reason_code" => "admitted")
      expect(ticket.reload).to be_checked_in
    end
  end

  it "ignores client preview_now and applies server time to queued scans" do
    recorded_at = Time.current.change(usec: 0) + 1.minute
    travel_to(recorded_at - 30.seconds) { prepare }
    expect(SiteSetting.pick(:scan_access_tracking_started_at)).to be_nil

    travel_to(recorded_at + 2.minutes) do
      expect(sync(source: "offline", occurred_at: recorded_at.iso8601(6), preview_now: { forged: true }))
        .to include("result" => "rejected", "reason_code" => "device_authorization_expired")
      expect(sync(sequence: 2, source: "online", occurred_at: recorded_at.iso8601(6), preview_now: recorded_at.iso8601(6)))
        .to include("result" => "rejected", "reason_code" => "device_authorization_expired")
    end
    expect(ticket.reload).to be_issued
  end

  it "holds without persisting, allows cancellation, and admits only on explicit confirmation" do
    type.update!(door_check_mode: "verify", door_alert_label: "CHECK ID", door_instructions: "Confirm graduation year",
      scanner_show_buyer: true)
    question = create(:registration_question, event: event, kind: :number, scope: :ticket, prompt: "Graduation Year", show_on_scanner: true)
    order.registration_responses.create!(ticket: ticket, registration_question: question, prompt_snapshot: question.prompt,
      kind_snapshot: RegistrationQuestion.kinds.fetch("number"), answered_at: Time.current, answer: { "value" => 1998 })
    prepare

    hold = scan
    expect(hold).to include("status" => "verification_required", "verification_required" => true)
    expect(hold.fetch("ticket")).to include("ticket_id" => ticket.id, "attendee_name" => "Maria Cruz",
      "buyer_name" => "Pat Cruz", "ticket_type_name" => "Alumni", "door_check_mode" => "verify",
      "door_alert_label" => "CHECK ID", "door_instructions" => "Confirm graduation year",
      "door_fields" => [{ "label" => "Graduation Year", "value" => "1998" }])
    # Canceling the hold sends no action. A second scan can still hold it.
    expect(scan).to eq(hold)
    expect(ticket.reload).to be_issued
    expect(ticket.admission_actions).to be_empty
    expect(device.reload.last_sequence).to eq(0)

    result = sync(confirmed: true)
    expect(result.fetch("ticket")).to include(hold.fetch("ticket").slice("buyer_name", "door_fields", "door_alert_label"))
    expect(result).to include("result" => "accepted")
    expect(sync(confirmed: true)).to eq(result)
    expect(ticket.reload).to be_checked_in
    expect(scan).to include("status" => "rejected", "reason_code" => "already_admitted")
    expect(sync(sequence: 2, confirmed: true)).to include("result" => "conflict", "reason_code" => "already_admitted")
  end

  it "rejects invalid, wrong-event, refund-pending and cancelled tickets ahead of verification" do
    type.update!(door_check_mode: "verify")
    prepare
    expect(scan(credential_hash: "a" * 64)).to include("status" => "rejected", "reason_code" => "credential_not_in_manifest")
    other = create(:ticket)
    expect(scan(ticket_id: other.id, credential_hash: Digest::SHA256.hexdigest(other.scan_credential)))
      .to include("status" => "rejected", "reason_code" => "credential_not_in_manifest")
    refund = create(:refund, order: order, status: :pending, provider_refund_id: nil, succeeded_at: nil)
    refund.refund_tickets.create!(ticket: ticket, amount_cents: refund.amount_cents)
    expect(scan).to include("status" => "rejected", "reason_code" => "refund_pending")
    ticket.update!(status: :cancelled)
    expect(scan).to include("status" => "rejected", "reason_code" => "cancelled")
    expect(ticket.reload).not_to be_checked_in
    expect(ticket.admission_actions).to be_empty
  end

  it "syncs a verified offline admission and rejects unconfirmed v2 actions", :post_rollout_scan_access do
    type.update!(door_check_mode: "verify")
    prepare
    expect(sync(source: "offline", confirmed: "true")).to include("result" => "rejected", "reason_code" => "verification_required")
    expect(ticket.reload).to be_issued
    expect(sync(sequence: 2, source: "offline", confirmed: true)).to include("result" => "accepted")
    expect(ticket.reload).to be_checked_in
    expect(ticket.admission_actions.result_accepted.sole.metadata).to include("confirmed" => true)
  end

  it "enforces a new live hold against a previously downloaded instant list" do
    prepare
    type.update!(door_check_mode: "verify")
    expect(scan).to include("status" => "verification_required", "verification_required" => true)
    expect(sync).to include("result" => "rejected", "reason_code" => "verification_required")
    expect(ticket.reload).to be_issued
    expect(sync(sequence: 2, confirmed: true)).to include("result" => "accepted")
  end
end

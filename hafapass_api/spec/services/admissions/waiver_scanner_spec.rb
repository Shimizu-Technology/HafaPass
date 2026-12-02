# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Admissions waiver scanner flag", type: :request, post_rollout_scan_access: true do
  let(:profile) { create(:organizer_profile) }
  let(:organization) { profile.organization }
  let(:owner) { profile.user }
  let(:event) { create(:event, :published, organizer_profile: profile, organization: organization, starts_at: 2.hours.from_now, ends_at: 6.hours.from_now) }
  let(:player_type) { create(:ticket_type, event: event, name: "Player", price_cents: 0, quantity_available: 50, door_check_mode: "instant") }
  let(:waiver) { create(:event_waiver, event: event, title: "Player Waiver", version: "1.0", required: true, active: true, ticket_type_ids: [player_type.id]) }
  let(:order) { create(:order, event: event, buyer_name: "Coach", buyer_email: "coach@example.test") }
  let(:unsigned_ticket) { create(:ticket, event: event, order: order, ticket_type: player_type, attendee_name: "Unsigned Player") }
  let(:signed_ticket) { create(:ticket, event: event, order: order, ticket_type: player_type, attendee_name: "Signed Player") }
  let(:device) { create(:scanner_device, event: event, organization: organization, user: owner) }
  let(:headers) { auth_headers(owner).merge("X-Organization-Id" => organization.id.to_s) }

  before do
    waiver
    unsigned_ticket
    order.waiver_acceptances.create!(
      ticket: signed_ticket, event_waiver: waiver, version: waiver.version, content_digest: waiver.content_digest,
      participant_name: "Signed Player", signed_name: "Signed Player", signing_method: "checkout", accepted_at: Time.current
    )
  end

  it "includes per-ticket waiver_signed bit in the manifest and updates on the next refresh after signing" do
    get "/api/v1/organizer/events/#{event.id}/scanner_devices/#{device.id}/manifest", headers: headers
    expect(response).to have_http_status(:ok)
    manifest_v1 = response.parsed_body
    tickets_v1 = manifest_v1.dig("payload", "tickets").index_by { |t| t["ticket_id"] }
    expect(tickets_v1[unsigned_ticket.id]["waiver_signed"]).to be(false)
    expect(tickets_v1[signed_ticket.id]["waiver_signed"]).to be(true)

    # Participant signs via sign-later link after the manifest was built
    link = Waivers::SigningLinks.issue!(ticket: unsigned_ticket, send_email: false)[:link]
    Waivers::SignViaLink.sign!(
      token: link.raw_token,
      waivers_payload: [{ event_waiver_id: waiver.id, version: "1.0", participant_name: "Unsigned Player", signed_name: "Unsigned Player" }]
    )

    # Even a background poll with known_digest receives the refreshed manifest immediately
    get "/api/v1/organizer/events/#{event.id}/scanner_devices/#{device.id}/manifest",
      params: { background: "1", known_digest: manifest_v1["digest"] }, headers: headers
    expect(response).to have_http_status(:ok)
    manifest_v2 = response.parsed_body
    expect(manifest_v2["unchanged"]).not_to be(true)
    expect(manifest_v2.dig("payload", "version")).to be > manifest_v1.dig("payload", "version")
    tickets_v2 = manifest_v2.dig("payload", "tickets").index_by { |t| t["ticket_id"] }
    expect(tickets_v2[unsigned_ticket.id]["waiver_signed"]).to be(true)
  end

  it "flags an unsigned waiver online as amber verification_required, accepts & flags unconfirmed offline admits as waiver_unverified, and records waiver_verified_at_door when confirmed" do
    second_unsigned = create(:ticket, event: event, order: order, ticket_type: player_type, attendee_name: "Second Unsigned")
    get "/api/v1/organizer/events/#{event.id}/scanner_devices/#{device.id}/manifest", headers: headers
    expect(response).to have_http_status(:ok)
    manifest_version = response.parsed_body.dig("payload", "version")
    cred_hash = Digest::SHA256.hexdigest(unsigned_ticket.scan_credential)
    second_cred_hash = Digest::SHA256.hexdigest(second_unsigned.scan_credential)

    # Online preview flags verification_required with waiver_signed: false
    post "/api/v1/organizer/events/#{event.id}/scanner_devices/#{device.id}/scan",
      params: { ticket_id: unsigned_ticket.id, credential_hash: cred_hash, manifest_version: manifest_version },
      headers: headers
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body["status"]).to eq("verification_required")
    expect(response.parsed_body["verification_required"]).to be(true)
    expect(response.parsed_body.dig("ticket", "waiver_signed")).to be(false)

    # Unconfirmed offline sync (old cached scanner) is ACCEPTED and flagged waiver_unverified (not rejected)
    post "/api/v1/organizer/events/#{event.id}/scanner_devices/#{device.id}/sync",
      params: {
        actions: [{
          action_uuid: SecureRandom.uuid,
          sequence: 1,
          manifest_version: manifest_version,
          occurred_at: Time.current.iso8601(6),
          kind: "admit",
          source: "offline",
          ticket_id: unsigned_ticket.id,
          credential_hash: cred_hash,
          confirmed: false
        }]
      },
      headers: headers,
      as: :json
    expect(response).to have_http_status(:ok)
    unverified_result = response.parsed_body.fetch("results").sole
    expect(unverified_result["result"]).to eq("accepted")
    expect(unverified_result.dig("details", "waiver_unverified")).to be(true)
    expect(unsigned_ticket.reload).to be_checked_in

    # Confirmed offline sync (new scanner after amber verify prompt) records waiver_verified_at_door
    post "/api/v1/organizer/events/#{event.id}/scanner_devices/#{device.id}/sync",
      params: {
        actions: [{
          action_uuid: SecureRandom.uuid,
          sequence: 2,
          manifest_version: manifest_version,
          occurred_at: Time.current.iso8601(6),
          kind: "admit",
          source: "offline",
          ticket_id: second_unsigned.id,
          credential_hash: second_cred_hash,
          confirmed: true
        }]
      },
      headers: headers,
      as: :json
    expect(response).to have_http_status(:ok)
    verified_result = response.parsed_body.fetch("results").sole
    expect(verified_result["result"]).to eq("accepted")
    expect(verified_result.dig("details", "waiver_verified_at_door")).to be(true)
    expect(second_unsigned.reload).to be_checked_in

    # Both flags surface in manager/door history
    get "/api/v1/organizer/events/#{event.id}/admissions", headers: headers
    expect(response).to have_http_status(:ok)
    actions_by_ticket = response.parsed_body.fetch("recent_actions").index_by { |a| a["ticket_id"] }
    expect(actions_by_ticket.fetch(unsigned_ticket.id).dig("details", "waiver_unverified")).to be(true)
    expect(actions_by_ticket.fetch(second_unsigned.id).dig("details", "waiver_verified_at_door")).to be(true)
  end
end

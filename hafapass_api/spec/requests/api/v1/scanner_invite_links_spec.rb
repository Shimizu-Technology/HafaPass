# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Volunteer scanner invite links", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:owner) { create(:user, first_name: "Ana", last_name: "Santos") }
  let(:profile) { create(:organizer_profile, :verified, user: owner) }
  let(:organization) { profile.organization }
  let(:event) do
    create(:event, :published,
      organization: organization,
      organizer_profile: profile,
      starts_at: 2.hours.from_now,
      ends_at: 8.hours.from_now)
  end
  let(:other_event) do
    create(:event, :published,
      organization: organization,
      organizer_profile: profile,
      starts_at: 3.hours.from_now,
      ends_at: 9.hours.from_now)
  end
  let(:owner_headers) { auth_headers(owner).merge("X-Organization-Id" => organization.id.to_s) }

  def create_link_via_api(headers: owner_headers, params: {})
    post "/api/v1/organizer/events/#{event.id}/scanner_invite_links", params: params, headers: headers
    response
  end

  describe "creating and listing links" do
    it "lets owners, org managers, event managers, and scanner leads create hashed single-event links" do
      res = create_link_via_api(params: { label: "Main Gate", max_uses: 15 })
      expect(res).to have_http_status(:created)

      body = res.parsed_body
      raw_token = body.fetch("token")
      expect(raw_token.length).to be >= 40
      expect(body.fetch("join_url")).to include("/scanner-invites/join?token=#{ERB::Util.url_encode(raw_token)}")
      expect(body).to include(
        "label" => "Main Gate",
        "status" => "active",
        "state" => "active",
        "effective" => true,
        "max_uses" => 15,
        "uses_count" => 0
      )
      expect(Time.iso8601(body.fetch("expires_at"))).to be_within(2.seconds).of(event.ends_at)

      link = EventScannerInviteLink.find(body.fetch("id"))
      expect(link.token_digest).to eq(EventScannerInviteLink.digest_token(raw_token))
      expect(link.attributes.values.map(&:to_s)).not_to include(raw_token)
      expect(AuditLog.where(action: "scanner_invite_link.created", auditable: link, event: event)).to exist

      # Index never discloses the raw token or digest
      get "/api/v1/organizer/events/#{event.id}/scanner_invite_links", headers: owner_headers
      expect(response).to have_http_status(:ok)
      listed = response.parsed_body.fetch("links").sole
      expect(listed.keys).not_to include("token", "token_digest", "join_url")

      # Org manager, event manager, and scanner lead can also create links
      org_manager = create(:user)
      create(:organization_membership, organization: organization, user: org_manager, role: :manager)
      expect(create_link_via_api(headers: auth_headers(org_manager).merge("X-Organization-Id" => organization.id.to_s))).to have_http_status(:created)

      event_manager = create(:user)
      create(:organization_membership, organization: organization, user: event_manager, role: :scanner)
      create(:event_staff_assignment, organization: organization, event: event, user: event_manager, role: :manager)
      expect(create_link_via_api(headers: auth_headers(event_manager).merge("X-Organization-Id" => organization.id.to_s))).to have_http_status(:created)

      scanner_lead = create(:user)
      create(:organization_membership, organization: organization, user: scanner_lead, role: :scanner)
      create(:event_staff_assignment, organization: organization, event: event, user: scanner_lead, role: :scanner_lead)
      lead_headers = auth_headers(scanner_lead).merge("X-Organization-Id" => organization.id.to_s)
      expect(create_link_via_api(headers: lead_headers, params: { label: "North Door" })).to have_http_status(:created)

      # Scanner lead cannot manage links on an unassigned event
      post "/api/v1/organizer/events/#{other_event.id}/scanner_invite_links", headers: lead_headers
      expect(response).to have_http_status(:forbidden)
    end

    it "forbids box_office, door scanner, marketer, and finance roles from managing scanner links" do
      %i[box_office scanner marketer finance].each do |role|
        user = create(:user)
        create(:organization_membership, organization: organization, user: user, role: role)
        if %i[box_office scanner].include?(role)
          create(:event_staff_assignment, organization: organization, event: event, user: user, role: role)
        end
        headers = auth_headers(user).merge("X-Organization-Id" => organization.id.to_s)
        get "/api/v1/organizer/events/#{event.id}/scanner_invite_links", headers: headers
        expect(response).to have_http_status(:forbidden), "Expected #{role} index forbidden"
        post "/api/v1/organizer/events/#{event.id}/scanner_invite_links", headers: headers
        expect(response).to have_http_status(:forbidden), "Expected #{role} create forbidden"
      end
    end

    it "validates expiry bounds, max_uses, event status, and invitation quota" do
      expect(create_link_via_api(params: { expires_at: 1.hour.ago.iso8601 })).to have_http_status(:unprocessable_content)
      expect(create_link_via_api(params: { expires_at: (event.ends_at + 4.days).iso8601 })).to have_http_status(:unprocessable_content)
      expect(create_link_via_api(params: { expires_at: (event.ends_at + 2.days).iso8601 })).to have_http_status(:created)
      expect(create_link_via_api(params: { max_uses: 0 })).to have_http_status(:unprocessable_content)
      expect(create_link_via_api(params: { max_uses: "abc" })).to have_http_status(:unprocessable_content)

      cancelled = create(:event, :cancelled, organization: organization, organizer_profile: profile,
        starts_at: 2.hours.from_now, ends_at: 6.hours.from_now)
      post "/api/v1/organizer/events/#{cancelled.id}/scanner_invite_links", headers: owner_headers
      expect(response).to have_http_status(:unprocessable_content)

      # Actor hourly quota (30/hr) blocks creation when exhausted
      OrganizationInvitationQuota::ACTOR_HOURLY_LIMIT.times do |i|
        OrganizationInvitationDispatch.create!(
          organization: organization,
          actor_user: owner,
          recipient: "quota-#{i}@example.test"
        )
      end
      res = create_link_via_api(params: { label: "Over quota" })
      expect(res).to have_http_status(:unprocessable_content)
      expect(res.parsed_body.fetch("error")).to include("30 invitations")
    end
  end

  describe "joining, role scoping, idempotency, expiry, and cap" do
    let(:volunteer) { create(:user, first_name: "Tasi", last_name: "Cruz", email: "tasi@example.com") }

    it "grants single-event door scanner access only, registers a bounded device, and is idempotent" do
      create_res = create_link_via_api(params: { label: "Door volunteers", max_uses: 1 })
      raw_token = create_res.parsed_body.fetch("token")
      link = EventScannerInviteLink.find(create_res.parsed_body.fetch("id"))

      post "/api/v1/scanner_invites/join", params: { token: raw_token }, headers: auth_headers(volunteer)
      expect(response).to have_http_status(:ok)
      body = response.parsed_body
      expect(body).to include(
        "already_joined" => false,
        "organization_id" => organization.id,
        "organization_name" => organization.name,
        "role" => "scanner",
        "role_label" => "Door scanner",
        "scanner_path" => "/dashboard/scanner?event=#{event.id}"
      )
      expect(body.dig("event", "id")).to eq(event.id)
      expect(link.reload.uses_count).to eq(1)
      expect(volunteer.reload.role).to eq("organizer")
      expect(AuditLog.where(action: "scanner_invite_link.joined", auditable: link, actor_user: volunteer, event: event)).to exist

      # Idempotent second open succeeds even though max_uses=1 is now reached
      post "/api/v1/scanner_invites/join", params: { token: raw_token }, headers: auth_headers(volunteer)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include("already_joined" => true)
      expect(link.reload.uses_count).to eq(1)
      expect(EventScannerInviteRedemption.where(event_scanner_invite_link: link, user: volunteer).count).to eq(1)

      # Role scope: can view & register scanner on THIS event only
      vol_headers = auth_headers(volunteer).merge("X-Organization-Id" => organization.id.to_s)
      get "/api/v1/organizer/events/#{event.id}", headers: vol_headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("permissions")).to include(
        "scan" => true,
        "view_events" => true,
        "box_office" => false,
        "view_attendees" => false,
        "view_finance" => false,
        "refund" => false,
        "manage_events" => false,
        "manage_staff" => false,
        "manage_scanner_invites" => false,
        "manage_organization" => false
      )

      # Cannot access another event, finances, box office, or attendee email list
      get "/api/v1/organizer/events/#{other_event.id}", headers: vol_headers
      expect(response).to have_http_status(:forbidden)
      get "/api/v1/organizer/finances", headers: vol_headers
      expect(response).to have_http_status(:forbidden)
      get "/api/v1/organizer/events/#{event.id}/attendees", headers: vol_headers
      expect(response).to have_http_status(:forbidden)
      get "/api/v1/organizer/events/#{event.id}/box_office/summary", headers: vol_headers
      expect(response).to have_http_status(:forbidden)

      # Can register scanner device on this event with lease capped by link expiry
      post "/api/v1/organizer/events/#{event.id}/scanner_devices",
        params: { identifier: "vol-phone-1", name: "Tasi's iPhone" },
        headers: vol_headers
      expect(response).to have_http_status(:created)
      expect(Time.iso8601(response.parsed_body.fetch("authorization_expires_at"))).to be <= link.expires_at + 1.second

      # A second distinct volunteer is blocked by max_uses: 1
      volunteer2 = create(:user)
      post "/api/v1/scanner_invites/join", params: { token: raw_token }, headers: auth_headers(volunteer2)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("error")).to include("volunteer limit")
    end

    it "ends volunteer access automatically when the link/event expires" do
      expires_at = 1.hour.from_now
      raw_token = create_link_via_api(params: { expires_at: expires_at.iso8601 }).parsed_body.fetch("token")

      post "/api/v1/scanner_invites/join", params: { token: raw_token }, headers: auth_headers(volunteer)
      expect(response).to have_http_status(:ok)

      vol_headers = auth_headers(volunteer).merge("X-Organization-Id" => organization.id.to_s)
      travel_to(expires_at + 1.minute) do
        expect(OrganizationAuthorization.allowed?(user: volunteer, organization: organization, permission: :scan, event: event)).to be(false)
        get "/api/v1/organizer/events/#{event.id}", headers: vol_headers
        expect(response).to have_http_status(:forbidden)

        # Late joiner cannot use expired link
        late_volunteer = create(:user)
        post "/api/v1/scanner_invites/join", params: { token: raw_token }, headers: auth_headers(late_volunteer)
        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body.fetch("error")).to include("expired")
      end
    end

    it "preserves an existing higher org membership role and lets a returning volunteer join a later event" do
      marketer = create(:user)
      create(:organization_membership, organization: organization, user: marketer, role: :marketer)
      raw_token = create_link_via_api.parsed_body.fetch("token")

      post "/api/v1/scanner_invites/join", params: { token: raw_token }, headers: auth_headers(marketer)
      expect(response).to have_http_status(:ok)
      expect(organization.organization_memberships.find_by!(user: marketer).role).to eq("marketer")
      expect(OrganizationAuthorization.allowed?(user: marketer, organization: organization, permission: :scan, event: event)).to be(true)

      # Returning volunteer whose prior night expired can join night 2 without reopening night 1
      night1_token = create_link_via_api(params: { expires_at: 30.minutes.from_now.iso8601 }).parsed_body.fetch("token")
      post "/api/v1/scanner_invites/join", params: { token: night1_token }, headers: auth_headers(volunteer)
      expect(response).to have_http_status(:ok)

      travel_to(45.minutes.from_now) do
        post "/api/v1/organizer/events/#{other_event.id}/scanner_invite_links", headers: owner_headers
        night2_token = response.parsed_body.fetch("token")

        post "/api/v1/scanner_invites/join", params: { token: night2_token }, headers: auth_headers(volunteer)
        expect(response).to have_http_status(:ok)
        expect(OrganizationAuthorization.allowed?(user: volunteer, organization: organization, permission: :scan, event: other_event)).to be(true)
        expect(OrganizationAuthorization.allowed?(user: volunteer, organization: organization, permission: :scan, event: event)).to be(false)
        expect(AuditLog.where(action: "organization.membership_updated", organization: organization)).to exist
      end
    end
  end

  describe "revoking links and individual volunteers" do
    let(:volunteer) { create(:user, first_name: "Niko", last_name: "Reyes", email: "niko@example.com") }

    it "revokes a link to stop new joins while keeping joined volunteers active" do
      create_res = create_link_via_api(params: { label: "Briefing link" })
      link_id = create_res.parsed_body.fetch("id")
      raw_token = create_res.parsed_body.fetch("token")

      post "/api/v1/scanner_invites/join", params: { token: raw_token }, headers: auth_headers(volunteer)
      expect(response).to have_http_status(:ok)

      delete "/api/v1/organizer/events/#{event.id}/scanner_invite_links/#{link_id}", headers: owner_headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include("status" => "revoked", "state" => "revoked", "effective" => false)
      expect(AuditLog.where(action: "scanner_invite_link.revoked", auditable_id: link_id)).to exist

      # New volunteer cannot join
      newcomer = create(:user)
      post "/api/v1/scanner_invites/join", params: { token: raw_token }, headers: auth_headers(newcomer)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("error")).to include("revoked")

      # Already-joined volunteer keeps access
      expect(OrganizationAuthorization.allowed?(user: volunteer, organization: organization, permission: :scan, event: event)).to be(true)
    end

    it "revokes an individual volunteer's event assignment and scanner device, hides email from scanner_lead, and blocks rejoin" do
      scanner_lead = create(:user, first_name: "Lead", last_name: "Door")
      create(:organization_membership, organization: organization, user: scanner_lead, role: :scanner)
      create(:event_staff_assignment, organization: organization, event: event, user: scanner_lead, role: :scanner_lead)
      lead_headers = auth_headers(scanner_lead).merge("X-Organization-Id" => organization.id.to_s)

      create_res = create_link_via_api(headers: lead_headers, params: { label: "Gate A" })
      link_id = create_res.parsed_body.fetch("id")
      raw_token = create_res.parsed_body.fetch("token")

      post "/api/v1/scanner_invites/join", params: { token: raw_token }, headers: auth_headers(volunteer)
      expect(response).to have_http_status(:ok)

      vol_headers = auth_headers(volunteer).merge("X-Organization-Id" => organization.id.to_s)
      post "/api/v1/organizer/events/#{event.id}/scanner_devices",
        params: { identifier: "niko-phone", name: "Niko Pixel" },
        headers: vol_headers
      expect(response).to have_http_status(:created)
      device = ScannerDevice.find(response.parsed_body.fetch("id"))

      # Scanner lead sees volunteer name (not email); owner sees email
      get "/api/v1/organizer/events/#{event.id}/scanner_invite_links", headers: lead_headers
      lead_volunteer_row = response.parsed_body.fetch("links").sole.fetch("volunteers").sole
      expect(lead_volunteer_row).to include("name" => "Niko Reyes", "active_devices_count" => 1)
      expect(lead_volunteer_row).not_to have_key("email")

      get "/api/v1/organizer/events/#{event.id}/scanner_invite_links", headers: owner_headers
      owner_volunteer_row = response.parsed_body.fetch("links").sole.fetch("volunteers").sole
      expect(owner_volunteer_row).to include("name" => "Niko Reyes", "email" => "niko@example.com")

      assignment_id = lead_volunteer_row.fetch("assignment_id")
      delete "/api/v1/organizer/events/#{event.id}/scanner_invite_links/#{link_id}/volunteers/#{assignment_id}",
        headers: lead_headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include("revoked_assignment_id" => assignment_id, "revoked_devices_count" => 1)

      expect(EventStaffAssignment.find(assignment_id).status).to eq("revoked")
      expect(device.reload.status).to eq("revoked")
      expect(device.revoked_at).to be_present
      expect(OrganizationAuthorization.allowed?(user: volunteer, organization: organization, permission: :scan, event: event)).to be(false)
      expect(AuditLog.where(action: "event_staff.revoked", auditable_id: assignment_id)).to exist
      expect(AuditLog.where(action: "scanner_device.revoked", auditable: device)).to exist
      expect(AuditLog.where(action: "scanner_invite_link.volunteer_revoked", auditable_id: link_id)).to exist

      # Revoked volunteer cannot rejoin through the same link
      post "/api/v1/scanner_invites/join", params: { token: raw_token }, headers: auth_headers(volunteer)
      expect(response).to have_http_status(:forbidden)
    end

    it "also revokes active scanner devices when revoking an assignment through staff_assignments#destroy" do
      raw_token = create_link_via_api.parsed_body.fetch("token")
      post "/api/v1/scanner_invites/join", params: { token: raw_token }, headers: auth_headers(volunteer)
      vol_headers = auth_headers(volunteer).merge("X-Organization-Id" => organization.id.to_s)
      post "/api/v1/organizer/events/#{event.id}/scanner_devices",
        params: { identifier: "niko-phone-2", name: "Niko iPhone" },
        headers: vol_headers
      device = ScannerDevice.find(response.parsed_body.fetch("id"))
      assignment = event.event_staff_assignments.find_by!(user: volunteer, role: :scanner)

      delete "/api/v1/organizer/events/#{event.id}/staff_assignments/#{assignment.id}", headers: owner_headers
      expect(response).to have_http_status(:no_content)
      expect(assignment.reload.status).to eq("revoked")
      expect(device.reload.status).to eq("revoked")
    end
  end

  describe "organizer verification gate" do
    let(:volunteer) { create(:user) }

    it "blocks create and join when verification gate is enabled and organizer is unverified" do
      unverified_owner = create(:user)
      unverified_profile = create(:organizer_profile, user: unverified_owner, verification_status: :unverified)
      unverified_org = unverified_profile.organization
      unverified_event = create(:event, :published,
        organization: unverified_org, organizer_profile: unverified_profile,
        starts_at: 2.hours.from_now, ends_at: 6.hours.from_now)
      headers = auth_headers(unverified_owner).merge("X-Organization-Id" => unverified_org.id.to_s)

      # Create while verification gate is off, then turn gate on to also test join block
      post "/api/v1/organizer/events/#{unverified_event.id}/scanner_invite_links", headers: headers
      expect(response).to have_http_status(:created)
      raw_token = response.parsed_body.fetch("token")

      allow(OrganizerProfile).to receive(:verification_gate_enabled?).and_return(true)

      post "/api/v1/organizer/events/#{unverified_event.id}/scanner_invite_links", headers: headers
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body.fetch("error")).to include("verification")

      post "/api/v1/scanner_invites/join", params: { token: raw_token }, headers: auth_headers(volunteer)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body.fetch("error")).to include("verification")
    end

    it "always blocks suspended organizers on create and join" do
      raw_token = create_link_via_api.parsed_body.fetch("token")
      profile.update!(verification_status: :suspended)

      expect(create_link_via_api).to have_http_status(:forbidden)
      post "/api/v1/scanner_invites/join", params: { token: raw_token }, headers: auth_headers(volunteer)
      expect(response).to have_http_status(:forbidden)
    end
  end

  describe "Rack::Attack NAT-friendly rate limiting on join" do
    before do
      Rack::Attack.enabled = true
      Rack::Attack.reset!
    end

    after do
      Rack::Attack.reset!
    end

    it "throttles a single user after 10 attempts while allowing many distinct volunteers on one shared venue IP" do
      raw_token = create_link_via_api.parsed_body.fetch("token")
      shared_ip = "203.0.113.42"

      # 12 distinct volunteers behind one gym Wi-Fi / CGNAT IP all succeed
      12.times do
        vol = create(:user)
        post "/api/v1/scanner_invites/join",
          params: { token: raw_token },
          headers: auth_headers(vol).merge("REMOTE_ADDR" => shared_ip)
        expect(response).to have_http_status(:ok)
      end

      # One user guessing tokens hits the per-user throttle on attempt 11
      guesser = create(:user)
      10.times do |i|
        post "/api/v1/scanner_invites/join",
          params: { token: "wrong-token-#{i}" },
          headers: auth_headers(guesser).merge("REMOTE_ADDR" => "198.51.100.7")
        expect(response).to have_http_status(:unprocessable_content)
      end

      post "/api/v1/scanner_invites/join",
        params: { token: "wrong-token-11" },
        headers: auth_headers(guesser).merge("REMOTE_ADDR" => "198.51.100.7")
      expect(response).to have_http_status(:too_many_requests)
    end
  end
end

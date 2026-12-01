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

  describe "event-scoped link grant, isolation, idempotency, expiry, and cap" do
    let(:volunteer) { create(:user, first_name: "Tasi", last_name: "Cruz", email: "tasi@example.com") }

    it "grants an event-scoped :scan redemption without creating org membership or staff assignment" do
      create_res = create_link_via_api(params: { label: "Door volunteers", max_uses: 1 })
      raw_token = create_res.parsed_body.fetch("token")
      link = EventScannerInviteLink.find(create_res.parsed_body.fetch("id"))

      post "/api/v1/scanner_invites/join", params: { token: raw_token }, headers: auth_headers(volunteer)
      expect(response).to have_http_status(:ok)
      body = response.parsed_body
      redemption = EventScannerInviteRedemption.find(body.fetch("redemption_id"))
      expect(body).to include(
        "already_joined" => false,
        "redemption_id" => redemption.id,
        "organization_id" => organization.id,
        "organization_name" => organization.name,
        "role" => "scanner",
        "role_label" => "Door scanner",
        "scanner_path" => "/dashboard/scanner?event=#{event.id}"
      )
      expect(body.dig("event", "id")).to eq(event.id)
      expect(link.reload.uses_count).to eq(1)

      # Neither an OrganizationMembership nor an EventStaffAssignment is created
      expect(organization.organization_memberships.where(user: volunteer)).not_to exist
      expect(event.event_staff_assignments.where(user: volunteer)).not_to exist
      expect(volunteer.reload.role).to eq("attendee")
      expect(AuditLog.where(action: "scanner_invite_link.joined", auditable: redemption, actor_user: volunteer, event: event)).to exist

      # /api/v1/me exposes scanner workspace only (no organizer workspace)
      get "/api/v1/me", headers: auth_headers(volunteer)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("workspace")).to eq(
        "organizations" => 0,
        "organizer" => false,
        "scanner" => true
      )

      # Idempotent second open succeeds even though max_uses=1 is now reached
      post "/api/v1/scanner_invites/join", params: { token: raw_token }, headers: auth_headers(volunteer)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include("already_joined" => true, "redemption_id" => redemption.id)
      expect(link.reload.uses_count).to eq(1)
      expect(EventScannerInviteRedemption.where(event_scanner_invite_link: link, user: volunteer).count).to eq(1)

      # Can access scanner context for THIS event only (lean payload)
      vol_headers = auth_headers(volunteer).merge("X-Organization-Id" => organization.id.to_s)
      get "/api/v1/organizer/events", params: { purpose: "scan" }, headers: vol_headers
      expect(response).to have_http_status(:ok)
      listed_events = response.parsed_body.fetch("events")
      expect(listed_events.pluck("id")).to eq([event.id])
      expect(listed_events.first.keys).not_to include("publish_checklist", "state_history", "ticket_types", "fee_policy")

      get "/api/v1/organizer/events/#{event.id}", headers: vol_headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.keys).not_to include("publish_checklist", "state_history", "ticket_types")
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

      # Cannot access non-scan events listing, another event, org-wide endpoints, finances, box office, or attendees
      get "/api/v1/organizer/events", headers: vol_headers
      expect(response).to have_http_status(:forbidden)
      get "/api/v1/organizer/events/summary", headers: vol_headers
      expect(response).to have_http_status(:forbidden)
      get "/api/v1/organizer/events/#{other_event.id}", headers: vol_headers
      expect(response).to have_http_status(:forbidden)
      get "/api/v1/organizer/organizations", headers: auth_headers(volunteer)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to eq([])
      get "/api/v1/organizer/organization", headers: vol_headers
      expect(response).to have_http_status(:forbidden)
      get "/api/v1/organizer_profile", headers: vol_headers
      expect(response).to have_http_status(:forbidden)
      get "/api/v1/organizer/card_present_account", headers: vol_headers
      expect(response).to have_http_status(:forbidden)
      get "/api/v1/organizer/finances", headers: vol_headers
      expect(response).to have_http_status(:forbidden)
      get "/api/v1/organizer/events/#{event.id}/attendees", headers: vol_headers
      expect(response).to have_http_status(:forbidden)
      get "/api/v1/organizer/events/#{event.id}/box_office/summary", headers: vol_headers
      expect(response).to have_http_status(:forbidden)

      # Can register scanner device, download manifest, and scan a ticket attributed to volunteer
      post "/api/v1/organizer/events/#{event.id}/scanner_devices",
        params: { identifier: "vol-phone-1", name: "Tasi's iPhone" },
        headers: vol_headers
      expect(response).to have_http_status(:created)
      device = ScannerDevice.find(response.parsed_body.fetch("id"))
      expect(Time.iso8601(response.parsed_body.fetch("authorization_expires_at"))).to be <= link.expires_at + 1.second

      ticket = create(:ticket, event: event, order: create(:order, event: event), ticket_type: create(:ticket_type, event: event))
      get "/api/v1/organizer/events/#{event.id}/scanner_devices/#{device.id}/manifest", headers: vol_headers
      expect(response).to have_http_status(:ok)
      manifest_version = response.parsed_body.dig("payload", "version")

      post "/api/v1/organizer/events/#{event.id}/scanner_devices/#{device.id}/sync",
        params: {
          actions: [{
            action_uuid: SecureRandom.uuid,
            sequence: 1,
            manifest_version: manifest_version,
            occurred_at: Time.current.iso8601(6),
            kind: "admit",
            source: "online",
            ticket_id: ticket.id,
            credential_hash: Digest::SHA256.hexdigest(ticket.scan_credential)
          }]
        },
        headers: vol_headers,
        as: :json
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("results", 0, "result")).to eq("accepted"), response.body
      expect(ticket.reload).to be_checked_in
      expect(event.admission_actions.last.actor_user_id).to eq(volunteer.id)

      # A second distinct volunteer is blocked by max_uses: 1
      volunteer2 = create(:user)
      post "/api/v1/scanner_invites/join", params: { token: raw_token }, headers: auth_headers(volunteer2)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("error")).to include("volunteer limit")
    end

    it "never restores higher privileges on another event behind an expired org membership" do
      expired_at = 2.hours.ago.change(usec: 0)
      membership = create(:organization_membership,
        organization: organization,
        user: volunteer,
        role: :scanner,
        status: :active,
        expires_at: expired_at)
      higher_assignment = create(:event_staff_assignment,
        organization: organization,
        event: other_event,
        user: volunteer,
        role: :manager,
        status: :active)

      # Before redeeming, expired membership blocks access on other_event
      expect(OrganizationAuthorization.allowed?(user: volunteer, organization: organization, permission: :manage_events, event: other_event)).to be(false)
      expect(OrganizationAuthorization.allowed?(user: volunteer, organization: organization, permission: :scan, event: other_event)).to be(false)

      raw_token = create_link_via_api(params: { label: "Night 2" }).parsed_body.fetch("token")
      post "/api/v1/scanner_invites/join", params: { token: raw_token }, headers: auth_headers(volunteer)
      expect(response).to have_http_status(:ok)

      # Owner-set membership deadline is completely untouched
      expect(membership.reload.expires_at).to eq(expired_at)
      expect(higher_assignment.reload.status).to eq("active")

      # No restored access on other_event (even though higher_assignment is active)
      expect(OrganizationAuthorization.allowed?(user: volunteer, organization: organization, permission: :manage_events, event: other_event)).to be(false)
      expect(OrganizationAuthorization.allowed?(user: volunteer, organization: organization, permission: :scan, event: other_event)).to be(false)
      expect(OrganizationAuthorization.allowed?(user: volunteer, organization: organization, permission: :view_events, event: other_event)).to be(false)

      vol_headers = auth_headers(volunteer).merge("X-Organization-Id" => organization.id.to_s)
      get "/api/v1/organizer/events/#{other_event.id}", headers: vol_headers
      expect(response).to have_http_status(:forbidden)
      patch "/api/v1/organizer/events/#{other_event.id}", params: { title: "Should fail" }, headers: vol_headers
      expect(response).to have_http_status(:forbidden)

      # On the link's own event, volunteer gets ONLY :scan and :view_events
      expect(OrganizationAuthorization.allowed?(user: volunteer, organization: organization, permission: :scan, event: event)).to be(true)
      expect(OrganizationAuthorization.allowed?(user: volunteer, organization: organization, permission: :manage_events, event: event)).to be(false)
      expect(OrganizationAuthorization.accessible_events(user: volunteer, organization: organization).pluck(:id)).to eq([event.id])
    end

    it "rolls back grants, counters, and audits cleanly when a join is rejected mid-transaction" do
      raw_token = create_link_via_api(params: { label: "Rollback test", max_uses: 5 }).parsed_body.fetch("token")
      link = EventScannerInviteLink.find_by_raw_token(raw_token)

      # Simulate an authorization error raised after writes have occurred inside the service
      allow(AuditLogger).to receive(:record!).and_raise(ScannerInvites::Manager::ForbiddenError, "Simulated late refusal")

      expect do
        post "/api/v1/scanner_invites/join", params: { token: raw_token }, headers: auth_headers(volunteer)
      end.not_to change(EventScannerInviteRedemption, :count)

      expect(response).to have_http_status(:forbidden)
      expect(link.reload.uses_count).to eq(0)
      expect(organization.organization_memberships.where(user: volunteer)).not_to exist
      expect(event.event_staff_assignments.where(user: volunteer)).not_to exist
      expect(AuditLog.where(action: "scanner_invite_link.joined", actor_user: volunteer)).not_to exist
    end

    it "allows accepting a pending higher-role org invitation after joining via a volunteer link" do
      post "/api/v1/organizer/memberships",
        params: { email: volunteer.email, role: "manager" },
        headers: owner_headers
      expect(response).to have_http_status(:created)
      invitation_token = response.parsed_body.fetch("invitation_token")

      # Join an event via volunteer link first
      scanner_token = create_link_via_api(params: { label: "Gate 1" }).parsed_body.fetch("token")
      post "/api/v1/scanner_invites/join", params: { token: scanner_token }, headers: auth_headers(volunteer)
      expect(response).to have_http_status(:ok)

      # Now accept the pending manager invitation
      post "/api/v1/organization_invitations/accept",
        params: { token: invitation_token },
        headers: auth_headers(volunteer)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include("organization_id" => organization.id, "role" => "manager")
      expect(organization.organization_memberships.effective.find_by!(user: volunteer)).to be_manager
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
      expect(OrganizationAuthorization.allowed?(user: marketer, organization: organization, permission: :scan, event: other_event)).to be(false)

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
        expect(organization.organization_memberships.where(user: volunteer)).not_to exist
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

    it "revokes an individual volunteer's link grant and scanner device, hides email from scanner_lead, and blocks rejoin" do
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
      expect(lead_volunteer_row).to include("name" => "Niko Reyes", "status" => "active", "effective" => true, "active_devices_count" => 1)
      expect(lead_volunteer_row).not_to have_key("email")

      get "/api/v1/organizer/events/#{event.id}/scanner_invite_links", headers: owner_headers
      owner_volunteer_row = response.parsed_body.fetch("links").sole.fetch("volunteers").sole
      expect(owner_volunteer_row).to include("name" => "Niko Reyes", "email" => "niko@example.com")

      redemption_id = lead_volunteer_row.fetch("redemption_id")
      delete "/api/v1/organizer/events/#{event.id}/scanner_invite_links/#{link_id}/volunteers/#{redemption_id}",
        headers: lead_headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include("revoked_redemption_id" => redemption_id, "revoked_devices_count" => 1)

      expect(EventScannerInviteRedemption.find(redemption_id)).to be_status_revoked
      expect(device.reload.status).to eq("revoked")
      expect(device.revoked_at).to be_present
      expect(OrganizationAuthorization.allowed?(user: volunteer, organization: organization, permission: :scan, event: event)).to be(false)
      expect(AuditLog.where(action: "scanner_device.revoked", auditable: device)).to exist
      expect(AuditLog.where(action: "scanner_invite_link.volunteer_revoked", auditable_id: redemption_id)).to exist

      # Revoked volunteer loses all organizer/scanner access immediately
      get "/api/v1/organizer/events", params: { purpose: "scan" }, headers: vol_headers
      expect(response).to have_http_status(:forbidden)
      get "/api/v1/organizer/events/#{event.id}", headers: vol_headers
      expect(response).to have_http_status(:forbidden)

      # Revoked volunteer cannot rejoin through the same link
      post "/api/v1/scanner_invites/join", params: { token: raw_token }, headers: auth_headers(volunteer)
      expect(response).to have_http_status(:forbidden)
    end

    it "does not revoke independent Event Manager or manual scanner assignments or their devices when revoking a link grant" do
      scanner_lead = create(:user, first_name: "Lead", last_name: "Door")
      create(:organization_membership, organization: organization, user: scanner_lead, role: :scanner)
      create(:event_staff_assignment, organization: organization, event: event, user: scanner_lead, role: :scanner_lead)
      lead_headers = auth_headers(scanner_lead).merge("X-Organization-Id" => organization.id.to_s)

      # Case A: Volunteer later promoted to Event Manager
      promoted_user = create(:user, first_name: "Promoted", last_name: "Manager")
      create(:organization_membership, organization: organization, user: promoted_user, role: :marketer)
      manager_assignment = create(:event_staff_assignment, organization: organization, event: event, user: promoted_user, role: :manager)

      # Case B: User with pre-existing manual scanner assignment
      manual_scanner = create(:user, first_name: "Manual", last_name: "Scanner")
      create(:organization_membership, organization: organization, user: manual_scanner, role: :scanner)
      manual_assignment = create(:event_staff_assignment, organization: organization, event: event, user: manual_scanner, role: :scanner)

      create_res = create_link_via_api(headers: lead_headers, params: { label: "Shared link" })
      link_id = create_res.parsed_body.fetch("id")
      raw_token = create_res.parsed_body.fetch("token")

      [promoted_user, manual_scanner].each do |staff_user|
        post "/api/v1/scanner_invites/join", params: { token: raw_token }, headers: auth_headers(staff_user)
        expect(response).to have_http_status(:ok)
        redemption_id = response.parsed_body.fetch("redemption_id")

        staff_headers = auth_headers(staff_user).merge("X-Organization-Id" => organization.id.to_s)
        post "/api/v1/organizer/events/#{event.id}/scanner_devices",
          params: { identifier: "device-#{staff_user.id}", name: "Staff phone" },
          headers: staff_headers
        expect(response).to have_http_status(:created)
        device = ScannerDevice.find(response.parsed_body.fetch("id"))

        # Scanner Lead revokes the volunteer link grant
        delete "/api/v1/organizer/events/#{event.id}/scanner_invite_links/#{link_id}/volunteers/#{redemption_id}",
          headers: lead_headers
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body).to include("revoked_redemption_id" => redemption_id, "revoked_devices_count" => 0)

        # Link grant is revoked, but device remains active because independent authority remains
        expect(EventScannerInviteRedemption.find(redemption_id)).to be_status_revoked
        expect(device.reload).to be_status_active
        expect(OrganizationAuthorization.allowed?(user: staff_user, organization: organization, permission: :scan, event: event)).to be(true)
      end

      expect(manager_assignment.reload).to be_status_active
      expect(OrganizationAuthorization.allowed?(user: promoted_user, organization: organization, permission: :manage_events, event: event)).to be(true)
      expect(manual_assignment.reload).to be_status_active
    end

    it "supports historical offline journal recovery for link-granted volunteers and respects revocation intervals" do
      start_time = Time.current.change(usec: 0) - 2.hours
      travel_to(start_time) do
        link_event = create(:event, :published,
          organization: organization,
          organizer_profile: profile,
          starts_at: start_time,
          ends_at: start_time + 8.hours)
        ticket = create(:ticket, event: link_event, order: create(:order, event: link_event), ticket_type: create(:ticket_type, event: link_event))

        post "/api/v1/organizer/events/#{link_event.id}/scanner_invite_links", headers: owner_headers
        link_id = response.parsed_body.fetch("id")
        raw_token = response.parsed_body.fetch("token")

        post "/api/v1/scanner_invites/join", params: { token: raw_token }, headers: auth_headers(volunteer)
        redemption_id = response.parsed_body.fetch("redemption_id")

        vol_headers = auth_headers(volunteer).merge("X-Organization-Id" => organization.id.to_s)
        post "/api/v1/organizer/events/#{link_event.id}/scanner_devices",
          params: { identifier: "vol-offline", name: "Offline Phone" },
          headers: vol_headers
        device = ScannerDevice.find(response.parsed_body.fetch("id"))

        get "/api/v1/organizer/events/#{link_event.id}/scanner_devices/#{device.id}/manifest", headers: vol_headers
        expect(response).to have_http_status(:ok)
        manifest_version = response.parsed_body.dig("payload", "version")

        # Revoke the volunteer 30 minutes later
        travel_to(start_time + 30.minutes)
        delete "/api/v1/organizer/events/#{link_event.id}/scanner_invite_links/#{link_id}/volunteers/#{redemption_id}",
          headers: owner_headers
        expect(response).to have_http_status(:ok)

        travel_to(start_time + 1.hour)
        # Scan recorded AFTER revocation is rejected
        post "/api/v1/organizer/events/#{link_event.id}/scanner_devices/#{device.id}/recover",
          params: {
            reason: "Manager reviewed gate backup log after volunteer phone dropped offline",
            window_start: start_time.iso8601(6),
            window_end: (Time.current - 1.second).iso8601(6),
            actions: [{
              action_uuid: SecureRandom.uuid,
              kind: "admit",
              source: "offline",
              sequence: 1,
              ticket_id: ticket.id,
              credential_hash: Digest::SHA256.hexdigest(ticket.scan_credential),
              manifest_version: manifest_version,
              occurred_at: (start_time + 35.minutes).iso8601(6)
            }]
          },
          headers: owner_headers,
          as: :json
        expect(response).to have_http_status(:unprocessable_content)

        # Scan recorded BEFORE revocation is accepted
        post "/api/v1/organizer/events/#{link_event.id}/scanner_devices/#{device.id}/recover",
          params: {
            reason: "Manager reviewed gate backup log after volunteer phone dropped offline",
            window_start: start_time.iso8601(6),
            window_end: (Time.current - 1.second).iso8601(6),
            actions: [{
              action_uuid: SecureRandom.uuid,
              kind: "admit",
              source: "offline",
              sequence: 1,
              ticket_id: ticket.id,
              credential_hash: Digest::SHA256.hexdigest(ticket.scan_credential),
              manifest_version: manifest_version,
              occurred_at: (start_time + 10.minutes).iso8601(6)
            }]
          },
          headers: owner_headers,
          as: :json
        expect(response).to have_http_status(:ok)
        expect(ticket.reload).to be_checked_in
      end
    end
  end

  describe "permission gating on organization-wide fields and card-present endpoint" do
    it "hides org-wide marketing, payout, event counts, and card-terminal status from scanner members" do
      organization.update!(
        marketing_mailing_address: "123 Marine Drive, Hagåtña, GU 96910",
        marketing_address_certified_at: Time.current
      )
      create(:connected_account, organization: organization, provider: "manual", status: :ready)
      create(:card_present_account, :verified, organization: organization)
      event
      other_event

      scanner_member = create(:user)
      create(:organization_membership, organization: organization, user: scanner_member, role: :scanner)
      create(:event_staff_assignment, organization: organization, event: event, user: scanner_member, role: :scanner)
      scanner_headers = auth_headers(scanner_member).merge("X-Organization-Id" => organization.id.to_s)

      get "/api/v1/organizer/organization", headers: scanner_headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include(
        "marketing_mailing_address" => nil,
        "marketing_address_ready" => nil,
        "payout_ready" => nil
      )

      get "/api/v1/organizer_profile", headers: scanner_headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include(
        "payout_ready" => nil,
        "ready_to_publish_free_events" => nil,
        "ready_to_publish_paid_events" => nil,
        "connected_account" => nil
      )
      expect(response.parsed_body.fetch("setup_progress")).to eq(
        "events_count" => 1,
        "published_events_count" => 1,
        "payout_method" => nil
      )

      get "/api/v1/organizer/card_present_account", headers: scanner_headers
      expect(response).to have_http_status(:forbidden)

      # Owner and assigned box_office staff still see the endpoints/fields they are authorized for
      get "/api/v1/organizer/organization", headers: owner_headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include(
        "marketing_mailing_address" => "123 Marine Drive, Hagåtña, GU 96910",
        "marketing_address_ready" => true
      )

      get "/api/v1/organizer_profile", headers: owner_headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("setup_progress")).to include(
        "events_count" => 2,
        "payout_method" => "manual"
      )

      box_office_user = create(:user)
      create(:organization_membership, organization: organization, user: box_office_user, role: :box_office)
      create(:event_staff_assignment, organization: organization, event: event, user: box_office_user, role: :box_office)
      get "/api/v1/organizer/card_present_account",
        headers: auth_headers(box_office_user).merge("X-Organization-Id" => organization.id.to_s)
      expect(response).to have_http_status(:ok)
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

      12.times do
        vol = create(:user)
        post "/api/v1/scanner_invites/join",
          params: { token: raw_token },
          headers: auth_headers(vol).merge("REMOTE_ADDR" => shared_ip)
        expect(response).to have_http_status(:ok)
      end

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

    it "rejects format-suffixed join paths and throttles repeated-slash and format variants" do
      guesser = create(:user)
      ip = "198.51.100.88"
      headers = auth_headers(guesser).merge("REMOTE_ADDR" => ip)

      # Format suffixes are disabled on the route (404), and still counted by Rack::Attack
      post "/api/v1/scanner_invites/join.json", params: { token: "bad-1" }, headers: headers
      expect(response).to have_http_status(:not_found)

      post "/api/v1/scanner_invites/join.foo_bar", params: { token: "bad-2" }, headers: headers
      expect(response).to have_http_status(:not_found)

      # Repeated slashes share the exact same per-user bucket
      8.times do |i|
        post "//api//v1//scanner_invites//join//", params: { token: "bad-slash-#{i}" }, headers: headers
        expect(response).to have_http_status(:unprocessable_content)
      end

      # Attempt 11 is throttled regardless of slash or format suffix variation
      post "//api//v1//scanner_invites//join//", params: { token: "bad-11" }, headers: headers
      expect(response).to have_http_status(:too_many_requests)

      post "/api/v1/scanner_invites/join.foo_bar", params: { token: "bad-12" }, headers: headers
      expect(response).to have_http_status(:too_many_requests)
    end
  end
end

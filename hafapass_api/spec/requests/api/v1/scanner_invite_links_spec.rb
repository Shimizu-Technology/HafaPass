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

  it "rejects new and existing volunteer links once the event is classified, with editing off" do
    allow(RegistrationClassification).to receive(:enabled?).and_return(false)
    _link, token = ScannerInvites::Manager.create!(event: event, actor: owner)
    volunteer = create(:user)
    ScannerInvites::Manager.join!(token: token, user: volunteer)
    expect(OrganizationAuthorization.accessible_events(user: volunteer, organization: organization)).to include(event)

    series = create(:event_series, organization: organization)
    EventSeriesMembership.insert!({ event_id: event.id, event_series_id: series.id, role: :registration, position: 0 })
    event.update_columns(external_id: SecureRandom.uuid, doors_open_at: nil)

    expect(ScannerInvites::Manager.event_eligible_for_link?(event)).to be(false)
    expect(OrganizationAuthorization.accessible_events(user: volunteer, organization: organization)).not_to include(event)
    expect { ScannerInvites::Manager.join!(token: token, user: create(:user)) }
      .to raise_error(ScannerInvites::Manager::ForbiddenError, /unavailable for registration events/)
    expect { ScannerInvites::Manager.create!(event: event, actor: create(:user, :admin)) }
      .to raise_error(ScannerInvites::Manager::ForbiddenError, /permission/)
  end

  describe "creating and listing links" do
    it "lets owners, org managers, event managers, and scanner leads create hashed single-event links" do
      res = create_link_via_api(params: { label: "Main Gate", max_uses: 15 })
      expect(res).to have_http_status(:created)

      body = res.parsed_body
      raw_token = body.fetch("token")
      expect(raw_token.length).to be >= 40
      join_uri = URI.parse(body.fetch("join_url"))
      expect(join_uri.path).to eq("/scanner-invites/join")
      expect(join_uri.query).to be_nil
      expect(join_uri.fragment).to eq("token=#{ERB::Util.url_encode(raw_token)}")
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

  describe "revoking links and individual volunteers", :post_rollout_scan_access do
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
        expect(ticket.reload).to be_issued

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
        expect(response.parsed_body.dig("results", 0, "result")).to eq("accepted")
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

  describe "organizer verification gate", :post_rollout_scan_access do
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

    it "always blocks suspended organizers on create, join, device registration, manifest download, live scan, and sync for existing volunteers" do
      raw_token = create_link_via_api.parsed_body.fetch("token")
      post "/api/v1/scanner_invites/join", params: { token: raw_token }, headers: auth_headers(volunteer)
      expect(response).to have_http_status(:ok)

      vol_headers = auth_headers(volunteer).merge("X-Organization-Id" => organization.id.to_s)
      post "/api/v1/organizer/events/#{event.id}/scanner_devices",
        params: { identifier: "susp-vol-phone", name: "Volunteer Gate" },
        headers: vol_headers
      expect(response).to have_http_status(:created)
      device_id = response.parsed_body.fetch("id")

      get "/api/v1/organizer/events/#{event.id}/scanner_devices/#{device_id}/manifest", headers: vol_headers
      expect(response).to have_http_status(:ok)
      manifest_version = response.parsed_body.dig("payload", "version")

      ticket_type = create(:ticket_type, event: event)
      order = create(:order, event: event)
      ticket = create(:ticket, event: event, order: order, ticket_type: ticket_type)
      cred_hash = Digest::SHA256.hexdigest(ticket.scan_credential)

      # Suspend the organizer after the volunteer already joined and registered a device
      profile.update!(verification_status: :suspended)

      expect(create_link_via_api).to have_http_status(:forbidden)
      new_volunteer = create(:user)
      post "/api/v1/scanner_invites/join", params: { token: raw_token }, headers: auth_headers(new_volunteer)
      expect(response).to have_http_status(:forbidden)

      # Existing volunteer can no longer register a device, download manifest, preview a live scan, or sync
      post "/api/v1/organizer/events/#{event.id}/scanner_devices",
        params: { identifier: "susp-vol-phone-2", name: "Second Phone" },
        headers: vol_headers
      expect(response).to have_http_status(:forbidden)

      get "/api/v1/organizer/events/#{event.id}/scanner_devices/#{device_id}/manifest", headers: vol_headers
      expect(response).to have_http_status(:forbidden)

      post "/api/v1/organizer/events/#{event.id}/scanner_devices/#{device_id}/scan",
        params: { ticket_id: ticket.id, credential_hash: cred_hash, manifest_version: manifest_version },
        headers: vol_headers
      expect(response).to have_http_status(:forbidden)

      post "/api/v1/organizer/events/#{event.id}/scanner_devices/#{device_id}/sync",
        params: {
          actions: [{
            action_uuid: SecureRandom.uuid,
            kind: "admit",
            source: "offline",
            sequence: 1,
            ticket_id: ticket.id,
            credential_hash: cred_hash,
            manifest_version: manifest_version,
            occurred_at: Time.current.iso8601(6)
          }]
        },
        headers: vol_headers,
        as: :json
      expect(response).to have_http_status(:forbidden)
      expect(ticket.reload).to be_issued

      # Cancelling an event also blocks existing volunteer link access
      profile.update!(verification_status: :verified)
      event.update!(status: :cancelled)
      get "/api/v1/organizer/events/#{event.id}/scanner_devices/#{device_id}/manifest", headers: vol_headers
      expect(response).to have_http_status(:forbidden)
    end

    it "prevents even a manager from renaming or updating last_seen_at on a revoked scanner device" do
      device = Admissions::DeviceRegistrar.call(event: event, user: owner, identifier: "revoked-mgr-device", name: "Original Gate")
      device.revoke!
      original_seen = device.reload.last_seen_at

      travel 5.minutes do
        patch "/api/v1/organizer/events/#{event.id}/scanner_devices/#{device.id}",
          params: { name: "Renamed After Revoke" },
          headers: auth_headers(owner).merge("X-Organization-Id" => organization.id.to_s)
        expect(response).to have_http_status(:forbidden)
      end

      expect(device.reload.name).to eq("Original Gate")
      expect(device.last_seen_at).to eq(original_seen)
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
      travel_to(Time.utc(2026, 12, 2, 12, 1, 0)) do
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
    end

    it "counts join attempts against the shared IP ceiling even when a narrower per-user throttle rejects" do
      travel_to(Time.utc(2026, 12, 2, 12, 1, 0)) do
        ip = "198.51.100.55"
        guesser = create(:user)
        other_user = create(:user)

        allow(ENV).to receive(:[]).and_call_original
        allow(ENV).to receive(:[]).with("RACK_ATTACK_SCANNER_INVITE_JOIN_PER_USER_10M").and_return("2")
        allow(ENV).to receive(:[]).with("RACK_ATTACK_SCANNER_INVITE_JOIN_PER_IP_10M").and_return("4")

        # 2 allowed (bad token -> 422), then 2 more rejected by per-user limit -> all 4 count toward IP limit
        2.times do |i|
          post "/api/v1/scanner_invites/join",
            params: { token: "bad-#{i}" },
            headers: auth_headers(guesser).merge("REMOTE_ADDR" => ip)
          expect(response).to have_http_status(:unprocessable_content)
        end

        2.times do |i|
          post "/api/v1/scanner_invites/join",
            params: { token: "bad-over-#{i}" },
            headers: auth_headers(guesser).merge("REMOTE_ADDR" => ip)
          expect(response).to have_http_status(:too_many_requests)
          expect(request.env["rack.attack.matched"]).to eq("scanner-invite-join/user")
        end

        # 5th request from a brand-new user on the same IP hits the shared IP limit immediately
        post "/api/v1/scanner_invites/join",
          params: { token: "bad-other" },
          headers: auth_headers(other_user).merge("REMOTE_ADDR" => ip)
        expect(response).to have_http_status(:too_many_requests)
        expect(request.env["rack.attack.matched"]).to eq("scanner-invite-join/ip")
      end
    end

    it "rejects format-suffixed join paths and throttles repeated-slash and format variants" do
      travel_to(Time.utc(2026, 12, 2, 12, 1, 0)) do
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

  describe "round-3 security and authority invariants", :post_rollout_scan_access do
    it "returns the lean scanner payload for mixed-membership callers and hides unassigned pass nights" do
      night_allowed = create(:event, :published, organization: organization, organizer_profile: profile, title: "Night 1 Allowed")
      night_hidden = create(:event, :published, organization: organization, organizer_profile: profile, title: "Night 2 Secret")
      pass_event = create(:event, :published,
        organization: organization,
        organizer_profile: profile,
        title: "Festival Pass Event",
        starts_at: 2.hours.from_now,
        ends_at: 8.hours.from_now)
      pass_tt = create(:ticket_type, event: pass_event, name: "All-Access Pass", is_pass: true, quantity_available: 100)
      pass_tt.ticket_type_included_events.create!(included_event: night_allowed, position: 0)
      pass_tt.ticket_type_included_events.create!(included_event: night_hidden, position: 1)
      EventStateChange.create!(
        event: pass_event,
        actor_user: owner,
        action: "postpone",
        from_status: "published",
        to_status: "published",
        reason: "Internal sponsor dispute",
        occurred_at: 1.hour.ago
      )

      # Case 1: Existing org scanner member with zero assignments + volunteer link on pass_event
      mixed_scanner = create(:user)
      create(:organization_membership, organization: organization, user: mixed_scanner, role: :scanner)
      post "/api/v1/organizer/events/#{pass_event.id}/scanner_invite_links", headers: owner_headers
      raw_token = response.parsed_body.fetch("token")
      post "/api/v1/scanner_invites/join", params: { token: raw_token }, headers: auth_headers(mixed_scanner)
      expect(response).to have_http_status(:ok)

      mixed_headers = auth_headers(mixed_scanner).merge("X-Organization-Id" => organization.id.to_s)
      [
        ["/api/v1/organizer/events/#{pass_event.id}", {}],
        ["/api/v1/organizer/events", { purpose: "scan" }],
        ["/api/v1/organizer/events", {}]
      ].each do |path, query|
        get path, params: query, headers: mixed_headers
        expect(response).to have_http_status(:ok)
        payload = query.empty? && path.end_with?(pass_event.id.to_s) ? response.parsed_body : response.parsed_body.fetch("events").sole
        expect(payload).to include("id" => pass_event.id, "title" => "Festival Pass Event")
        expect(payload.dig("permissions", "scan")).to eq(true)
        expect(payload.keys).not_to include("state_history", "ticket_types", "publish_checklist", "sales_status")
        expect(response.body).not_to include("Internal sponsor dispute", "Night 2 Secret", "Night 1 Allowed")
      end

      # Case 2: Box office member assigned to pass_event + night_allowed ONLY (no grant on night_hidden),
      # plus a volunteer link on other_event (only scanner authority on other_event).
      box_office_user = create(:user)
      create(:organization_membership, organization: organization, user: box_office_user, role: :box_office)
      create(:event_staff_assignment, organization: organization, event: pass_event, user: box_office_user, role: :box_office)
      create(:event_staff_assignment, organization: organization, event: night_allowed, user: box_office_user, role: :box_office)

      post "/api/v1/organizer/events/#{other_event.id}/scanner_invite_links", headers: owner_headers
      other_token = response.parsed_body.fetch("token")
      post "/api/v1/scanner_invites/join", params: { token: other_token }, headers: auth_headers(box_office_user)
      expect(response).to have_http_status(:ok)

      bo_headers = auth_headers(box_office_user).merge("X-Organization-Id" => organization.id.to_s)
      get "/api/v1/organizer/events/#{pass_event.id}", headers: bo_headers
      expect(response).to have_http_status(:ok)
      bo_pass_tt = response.parsed_body.fetch("ticket_types").sole
      expect(bo_pass_tt.fetch("included_event_ids")).to eq([night_allowed.id])
      expect(bo_pass_tt.fetch("included_events").map { |ev| ev["id"] }).to eq([night_allowed.id])
      expect(response.body).not_to include("Night 2 Secret")

      get "/api/v1/organizer/events/#{other_event.id}", headers: bo_headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.keys).not_to include("state_history", "ticket_types", "publish_checklist", "sales_status")

      get "/api/v1/organizer/events", params: { purpose: "scan" }, headers: bo_headers
      expect(response).to have_http_status(:ok)
      by_id = response.parsed_body.fetch("events").index_by { |ev| ev["id"] }
      expect(by_id.fetch(pass_event.id)).to have_key("ticket_types")
      expect(by_id.fetch(pass_event.id).fetch("ticket_types").sole.fetch("included_event_ids")).to eq([night_allowed.id])
      expect(by_id.fetch(other_event.id).keys).not_to include("state_history", "ticket_types", "publish_checklist", "sales_status")

      # Org owner still sees every included night
      get "/api/v1/organizer/events/#{pass_event.id}", headers: owner_headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("ticket_types").sole.fetch("included_event_ids")).to eq([night_allowed.id, night_hidden.id])
    end

    it "preserves offline journal recovery when a link-only volunteer later accepts their first organization invitation" do
      volunteer = create(:user, email: "volunteer-promo@example.test")
      start_time = Time.current.change(usec: 0) - 3.hours

      travel_to(start_time) do
        link_event = create(:event, :published,
          organization: organization,
          organizer_profile: profile,
          starts_at: start_time,
          ends_at: start_time + 8.hours)
        ticket_valid = create(:ticket, event: link_event, order: create(:order, event: link_event), ticket_type: create(:ticket_type, event: link_event))
        ticket_gap = create(:ticket, event: link_event, order: create(:order, event: link_event), ticket_type: create(:ticket_type, event: link_event))

        post "/api/v1/organizer/events/#{link_event.id}/scanner_invite_links",
          params: { expires_at: (start_time + 30.minutes).iso8601 },
          headers: owner_headers
        expect(response).to have_http_status(:created)
        raw_token = response.parsed_body.fetch("token")

        post "/api/v1/scanner_invites/join", params: { token: raw_token }, headers: auth_headers(volunteer)
        expect(response).to have_http_status(:ok)

        vol_headers = auth_headers(volunteer).merge("X-Organization-Id" => organization.id.to_s)
        post "/api/v1/organizer/events/#{link_event.id}/scanner_devices",
          params: { identifier: "vol-invite-accept", name: "Gate Phone" },
          headers: vol_headers
        expect(response).to have_http_status(:created)
        device = ScannerDevice.find(response.parsed_body.fetch("id"))

        get "/api/v1/organizer/events/#{link_event.id}/scanner_devices/#{device.id}/manifest", headers: vol_headers
        expect(response).to have_http_status(:ok)
        manifest_version = response.parsed_body.dig("payload", "version")

        # Volunteer later accepts their first organization invitation (as manager) AFTER the short link expired
        travel_to(start_time + 1.hour)
        _invitation, accept_token = OrganizationTeam.invite!(
          organization: organization,
          actor: owner,
          email: volunteer.email,
          role: "manager"
        )
        OrganizationInvitation.accept!(token: accept_token, user: volunteer)

        travel_to(start_time + 2.hours)
        # Scan taken during the original link grant interval (start + 15m) is recoverable!
        post "/api/v1/organizer/events/#{link_event.id}/scanner_devices/#{device.id}/recover",
          params: {
            reason: "Manager verified paper log for volunteer who later joined org team",
            window_start: start_time.iso8601(6),
            window_end: (Time.current - 1.second).iso8601(6),
            actions: [{
              action_uuid: SecureRandom.uuid,
              kind: "admit",
              source: "offline",
              sequence: 1,
              ticket_id: ticket_valid.id,
              credential_hash: Digest::SHA256.hexdigest(ticket_valid.scan_credential),
              manifest_version: manifest_version,
              occurred_at: (start_time + 15.minutes).iso8601(6)
            }]
          },
          headers: owner_headers,
          as: :json
        expect(response).to have_http_status(:ok), response.body
        expect(response.parsed_body.dig("results", 0, "result")).to eq("accepted")
        expect(ticket_valid.reload).to be_checked_in

        # Scan in the unauthorized gap (start + 45m, after link expiry and before invitation acceptance) is still rejected
        post "/api/v1/organizer/events/#{link_event.id}/scanner_devices/#{device.id}/recover",
          params: {
            reason: "Manager verified paper log for volunteer who later joined org team",
            window_start: start_time.iso8601(6),
            window_end: (Time.current - 1.second).iso8601(6),
            actions: [{
              action_uuid: SecureRandom.uuid,
              kind: "admit",
              source: "offline",
              sequence: 2,
              ticket_id: ticket_gap.id,
              credential_hash: Digest::SHA256.hexdigest(ticket_gap.scan_credential),
              manifest_version: manifest_version,
              occurred_at: (start_time + 45.minutes).iso8601(6)
            }]
          },
          headers: owner_headers,
          as: :json
        expect(response).to have_http_status(:unprocessable_content)
        expect(ticket_gap.reload).to be_issued
      end
    end

    it "refuses gap scans after a short link expires and a later link renews the same device with a spanning manifest" do
      volunteer = create(:user)
      start_time = Time.current.change(usec: 0) - 2.hours

      travel_to(start_time) do
        link_event = create(:event, :published,
          organization: organization,
          organizer_profile: profile,
          starts_at: start_time,
          ends_at: start_time + 10.hours)
        ticket_type = create(:ticket_type, event: link_event)
        ticket_pre_lapse = create(:ticket, event: link_event, order: create(:order, event: link_event), ticket_type: ticket_type)
        ticket_gap = create(:ticket, event: link_event, order: create(:order, event: link_event), ticket_type: ticket_type)
        ticket_new_grant = create(:ticket, event: link_event, order: create(:order, event: link_event), ticket_type: ticket_type)

        # Link 1 valid for 30 minutes
        post "/api/v1/organizer/events/#{link_event.id}/scanner_invite_links",
          params: { label: "Shift 1", expires_at: (start_time + 30.minutes).iso8601 },
          headers: owner_headers
        expect(response).to have_http_status(:created)
        token_1 = response.parsed_body.fetch("token")

        post "/api/v1/scanner_invites/join", params: { token: token_1 }, headers: auth_headers(volunteer)
        expect(response).to have_http_status(:ok)

        vol_headers = auth_headers(volunteer).merge("X-Organization-Id" => organization.id.to_s)
        post "/api/v1/organizer/events/#{link_event.id}/scanner_devices",
          params: { identifier: "gap-bridge-phone", name: "South Gate" },
          headers: vol_headers
        expect(response).to have_http_status(:created)
        device = ScannerDevice.find(response.parsed_body.fetch("id"))

        # Download manifest M1 (valid far past Shift 1's 30-minute expiry — spans the gap)
        get "/api/v1/organizer/events/#{link_event.id}/scanner_devices/#{device.id}/manifest", headers: vol_headers
        expect(response).to have_http_status(:ok)
        manifest_version = response.parsed_body.dig("payload", "version")
        manifest_expires_at = Time.iso8601(response.parsed_body.dig("payload", "expires_at"))
        expect(manifest_expires_at).to be > (start_time + 2.hours)

        # Shift 1 expires at +30m; gap is +30m..+60m; Shift 2 starts at +60m
        travel_to(start_time + 60.minutes)
        post "/api/v1/organizer/events/#{link_event.id}/scanner_invite_links",
          params: { label: "Shift 2", expires_at: (start_time + 5.hours).iso8601 },
          headers: owner_headers
        expect(response).to have_http_status(:created)
        token_2 = response.parsed_body.fetch("token")

        post "/api/v1/scanner_invites/join", params: { token: token_2 }, headers: auth_headers(volunteer)
        expect(response).to have_http_status(:ok)

        # Renew the SAME device identifier under Shift 2
        post "/api/v1/organizer/events/#{link_event.id}/scanner_devices",
          params: { identifier: "gap-bridge-phone", name: "South Gate" },
          headers: vol_headers
        expect(response).to have_http_status(:created)
        expect(response.parsed_body.fetch("id")).to eq(device.id)
        expect(device.reload.authorization_started_at).to be_within(2.seconds).of(start_time + 60.minutes)

        travel_to(start_time + 65.minutes)

        # 1. Syncing an offline scan from the unauthorized gap (+45m) is rejected
        post "/api/v1/organizer/events/#{link_event.id}/scanner_devices/#{device.id}/sync",
          params: {
            actions: [{
              action_uuid: SecureRandom.uuid,
              kind: "admit",
              source: "offline",
              sequence: 1,
              ticket_id: ticket_gap.id,
              credential_hash: Digest::SHA256.hexdigest(ticket_gap.scan_credential),
              manifest_version: manifest_version,
              occurred_at: (start_time + 45.minutes).iso8601(6)
            }]
          },
          headers: vol_headers,
          as: :json
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body.dig("results", 0)).to include(
          "result" => "rejected",
          "reason_code" => "device_authorization_expired"
        )
        expect(ticket_gap.reload).to be_issued

        # 2. A fresh device registered under Shift 2 also rejects the gap scan (+45m)
        post "/api/v1/organizer/events/#{link_event.id}/scanner_devices",
          params: { identifier: "gap-bridge-phone-2", name: "South Gate Backup" },
          headers: vol_headers
        expect(response).to have_http_status(:created)
        device_2 = ScannerDevice.find(response.parsed_body.fetch("id"))

        post "/api/v1/organizer/events/#{link_event.id}/scanner_devices/#{device_2.id}/sync",
          params: {
            actions: [{
              action_uuid: SecureRandom.uuid,
              kind: "admit",
              source: "offline",
              sequence: 1,
              ticket_id: ticket_gap.id,
              credential_hash: Digest::SHA256.hexdigest(ticket_gap.scan_credential),
              manifest_version: manifest_version,
              occurred_at: (start_time + 45.minutes).iso8601(6)
            }]
          },
          headers: vol_headers,
          as: :json
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body.dig("results", 0)).to include(
          "result" => "rejected",
          "reason_code" => "device_authorization_expired"
        )
        expect(ticket_gap.reload).to be_issued

        # 3. A scan taken during Shift 2 (+62m) succeeds on the renewed device
        post "/api/v1/organizer/events/#{link_event.id}/scanner_devices/#{device.id}/sync",
          params: {
            actions: [{
              action_uuid: SecureRandom.uuid,
              kind: "admit",
              source: "offline",
              sequence: 2,
              ticket_id: ticket_new_grant.id,
              credential_hash: Digest::SHA256.hexdigest(ticket_new_grant.scan_credential),
              manifest_version: manifest_version,
              occurred_at: (start_time + 62.minutes).iso8601(6)
            }]
          },
          headers: vol_headers,
          as: :json
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body.dig("results", 0)).to include("result" => "accepted")
        expect(ticket_new_grant.reload).to be_checked_in

        # 4. Manager journal recovery rejects the gap scan (+45m) but still recovers a legitimate Shift 1 scan (+15m)
        post "/api/v1/organizer/events/#{link_event.id}/scanner_devices/#{device.id}/recover",
          params: {
            reason: "Manager checked gate records across both volunteer shifts",
            window_start: start_time.iso8601(6),
            window_end: (Time.current - 1.second).iso8601(6),
            actions: [{
              action_uuid: SecureRandom.uuid,
              kind: "admit",
              source: "offline",
              sequence: 3,
              ticket_id: ticket_gap.id,
              credential_hash: Digest::SHA256.hexdigest(ticket_gap.scan_credential),
              manifest_version: manifest_version,
              occurred_at: (start_time + 45.minutes).iso8601(6)
            }]
          },
          headers: owner_headers,
          as: :json
        expect(response).to have_http_status(:unprocessable_content)
        expect(ticket_gap.reload).to be_issued

        post "/api/v1/organizer/events/#{link_event.id}/scanner_devices/#{device.id}/recover",
          params: {
            reason: "Manager checked gate records across both volunteer shifts",
            window_start: start_time.iso8601(6),
            window_end: (Time.current - 1.second).iso8601(6),
            actions: [{
              action_uuid: SecureRandom.uuid,
              kind: "admit",
              source: "offline",
              sequence: 3,
              ticket_id: ticket_pre_lapse.id,
              credential_hash: Digest::SHA256.hexdigest(ticket_pre_lapse.scan_credential),
              manifest_version: manifest_version,
              occurred_at: (start_time + 15.minutes).iso8601(6)
            }]
          },
          headers: owner_headers,
          as: :json
        expect(response).to have_http_status(:ok)
        expect(ticket_pre_lapse.reload).to be_checked_in
      end
    end

    it "forbids cross-event device renames and keeps revoked devices immutable to owners" do
      volunteer = create(:user)

      # Volunteer joins Event A and registers device A
      post "/api/v1/organizer/events/#{event.id}/scanner_invite_links", headers: owner_headers
      link_a_id = response.parsed_body.fetch("id")
      token_a = response.parsed_body.fetch("token")
      post "/api/v1/scanner_invites/join", params: { token: token_a }, headers: auth_headers(volunteer)
      redemption_a_id = response.parsed_body.fetch("redemption_id")

      vol_headers = auth_headers(volunteer).merge("X-Organization-Id" => organization.id.to_s)
      post "/api/v1/organizer/events/#{event.id}/scanner_devices",
        params: { identifier: "event-a-phone", name: "Event A Gate" },
        headers: vol_headers
      expect(response).to have_http_status(:created)
      device_a = ScannerDevice.find(response.parsed_body.fetch("id"))

      # While active on Event A, owner CAN rename their active device
      patch "/api/v1/organizer/events/#{event.id}/scanner_devices/#{device_a.id}",
        params: { name: "Event A North Gate" },
        headers: vol_headers
      expect(response).to have_http_status(:ok)
      expect(device_a.reload.name).to eq("Event A North Gate")

      # If manager revokes device A while volunteer still holds Event A link, device A is immutable to owner
      delete "/api/v1/organizer/events/#{event.id}/scanner_devices/#{device_a.id}", headers: owner_headers
      expect(response).to have_http_status(:no_content)
      patch "/api/v1/organizer/events/#{event.id}/scanner_devices/#{device_a.id}",
        params: { name: "Renamed Revoked Device" },
        headers: vol_headers
      expect(response).to have_http_status(:forbidden)
      expect(device_a.reload.name).to eq("Event A North Gate")

      # Register a second active device on Event A, then revoke volunteer's Event A link and grant them Event B link
      post "/api/v1/organizer/events/#{event.id}/scanner_devices",
        params: { identifier: "event-a-phone-2", name: "Event A Second Gate" },
        headers: vol_headers
      expect(response).to have_http_status(:created)
      device_a2 = ScannerDevice.find(response.parsed_body.fetch("id"))

      delete "/api/v1/organizer/events/#{event.id}/scanner_invite_links/#{link_a_id}/volunteers/#{redemption_a_id}",
        headers: owner_headers
      expect(response).to have_http_status(:ok)

      # Also simulate an unrevoked old device on Event A (e.g., after Event A link naturally expired)
      device_a3 = create(:scanner_device, organization: organization, event: event, user: volunteer,
        identifier: "event-a-phone-3", name: "Event A Expired Link Gate")

      post "/api/v1/organizer/events/#{other_event.id}/scanner_invite_links", headers: owner_headers
      token_b = response.parsed_body.fetch("token")
      post "/api/v1/scanner_invites/join", params: { token: token_b }, headers: auth_headers(volunteer)
      expect(response).to have_http_status(:ok)

      # Having an active grant on Event B must NEVER allow renaming Event A devices (revoked or active)
      [device_a, device_a2, device_a3].each do |old_device|
        original_name = old_device.name
        patch "/api/v1/organizer/events/#{event.id}/scanner_devices/#{old_device.id}",
          params: { name: "Cross-Event Tamper" },
          headers: vol_headers
        expect(response).to have_http_status(:forbidden)
        expect(old_device.reload.name).to eq(original_name)
      end

      # Manager with :manage_staff on Event A can still update device name
      patch "/api/v1/organizer/events/#{event.id}/scanner_devices/#{device_a3.id}",
        params: { name: "Manager Renamed Gate" },
        headers: owner_headers
      expect(response).to have_http_status(:ok)
      expect(device_a3.reload.name).to eq("Manager Renamed Gate")
    end

    it "cascades org membership revocation to volunteer link redemptions, blocks revoked-interval live sync after re-invitation, and rejects reactivated assignment gaps" do
      start_time = Time.current.change(usec: 0) - 2.hours
      travel_to(start_time) do
        link_event = create(:event, :published,
          organization: organization,
          organizer_profile: profile,
          starts_at: start_time,
          ends_at: start_time + 8.hours)
        ticket_type = create(:ticket_type, event: link_event)
        ticket_pre_revoke = create(:ticket, event: link_event, order: create(:order, event: link_event), ticket_type: ticket_type)
        ticket_revoked_gap = create(:ticket, event: link_event, order: create(:order, event: link_event), ticket_type: ticket_type)
        ticket_reactivated_gap = create(:ticket, event: link_event, order: create(:order, event: link_event), ticket_type: ticket_type)
        ticket_after_reactivation = create(:ticket, event: link_event, order: create(:order, event: link_event), ticket_type: ticket_type)

        # (b) Org member with live volunteer link grant
        member_user = create(:user, email: "link-and-member@example.test")
        membership = create(:organization_membership, organization: organization, user: member_user, role: :marketer, invited_email: member_user.email)

        post "/api/v1/organizer/events/#{link_event.id}/scanner_invite_links", headers: owner_headers
        expect(response).to have_http_status(:created)
        raw_token = response.parsed_body.fetch("token")

        post "/api/v1/scanner_invites/join", params: { token: raw_token }, headers: auth_headers(member_user)
        expect(response).to have_http_status(:ok)
        redemption = EventScannerInviteRedemption.find(response.parsed_body.fetch("redemption_id"))

        member_headers = auth_headers(member_user).merge("X-Organization-Id" => organization.id.to_s)
        post "/api/v1/organizer/events/#{link_event.id}/scanner_devices",
          params: { identifier: "member-link-phone", name: "Link Gate" },
          headers: member_headers
        expect(response).to have_http_status(:created)
        link_device = ScannerDevice.find(response.parsed_body.fetch("id"))

        get "/api/v1/organizer/events/#{link_event.id}/scanner_devices/#{link_device.id}/manifest", headers: member_headers
        expect(response).to have_http_status(:ok)
        manifest_version = response.parsed_body.dig("payload", "version")

        # Revoke org membership via API at +20m -> cascades to redemption
        travel_to(start_time + 20.minutes)
        delete "/api/v1/organizer/memberships/#{membership.id}", headers: owner_headers
        expect(response).to have_http_status(:no_content)
        expect(redemption.reload).to be_status_revoked

        # Re-invite and accept as manager at +50m -> old redemption does NOT revive
        travel_to(start_time + 50.minutes)
        post "/api/v1/organizer/memberships", params: { email: member_user.email, role: "manager" }, headers: owner_headers
        expect(response).to have_http_status(:created)
        invite_token = response.parsed_body.fetch("invitation_token")
        post "/api/v1/organization_invitations/accept", params: { token: invite_token }, headers: auth_headers(member_user)
        expect(response).to have_http_status(:ok)
        expect(redemption.reload).to be_status_revoked

        # Live sync of revoked-interval scan (+35m) is rejected
        travel_to(start_time + 55.minutes)
        post "/api/v1/organizer/events/#{link_event.id}/scanner_devices/#{link_device.id}/sync",
          params: {
            actions: [{
              action_uuid: SecureRandom.uuid, kind: "admit", source: "offline", sequence: 1,
              ticket_id: ticket_revoked_gap.id, credential_hash: Digest::SHA256.hexdigest(ticket_revoked_gap.scan_credential),
              manifest_version: manifest_version, occurred_at: (start_time + 35.minutes).iso8601(6)
            }]
          },
          headers: member_headers,
          as: :json
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body.dig("results", 0)).to include("result" => "rejected", "reason_code" => "device_authorization_expired")
        expect(ticket_revoked_gap.reload).to be_issued

        # Legitimate pre-revocation scan (+10m) is still recoverable via manager journal recovery
        post "/api/v1/organizer/events/#{link_event.id}/scanner_devices/#{link_device.id}/recover",
          params: {
            reason: "Manager reviewed gate log from before membership revocation",
            window_start: start_time.iso8601(6),
            window_end: (Time.current - 1.second).iso8601(6),
            actions: [{
              action_uuid: SecureRandom.uuid, kind: "admit", source: "offline", sequence: 2,
              ticket_id: ticket_pre_revoke.id, credential_hash: Digest::SHA256.hexdigest(ticket_pre_revoke.scan_credential),
              manifest_version: manifest_version, occurred_at: (start_time + 10.minutes).iso8601(6)
            }]
          },
          headers: owner_headers,
          as: :json
        expect(response).to have_http_status(:ok), response.body
        expect(ticket_pre_revoke.reload).to be_checked_in

        # (c) Reactivating an event assignment via POST /staff_assignments resets scan_access_started_at
        travel_to(start_time)
        door_staff = create(:user, email: "reactivate-api-staff@example.test")
        create(:organization_membership, organization: organization, user: door_staff, role: :scanner)
        post "/api/v1/organizer/events/#{link_event.id}/staff_assignments",
          params: { user_id: door_staff.id, role: "scanner", expires_at: (start_time + 20.minutes).iso8601(6) },
          headers: owner_headers,
          as: :json
        expect(response).to have_http_status(:created)
        assignment = EventStaffAssignment.find(response.parsed_body.fetch("id"))

        door_headers = auth_headers(door_staff).merge("X-Organization-Id" => organization.id.to_s)
        post "/api/v1/organizer/events/#{link_event.id}/scanner_devices",
          params: { identifier: "door-reactivate-phone", name: "West Gate" },
          headers: door_headers
        expect(response).to have_http_status(:created)
        door_device = ScannerDevice.find(response.parsed_body.fetch("id"))
        # Extend device lease independently (e.g., if staff had a longer lease) so only assignment gap is tested
        door_device.update!(authorization_expires_at: start_time + 4.hours)

        # Assignment expires at +20m; reactivated via POST /staff_assignments at +50m
        travel_to(start_time + 50.minutes)
        post "/api/v1/organizer/events/#{link_event.id}/staff_assignments",
          params: { user_id: door_staff.id, role: "scanner", expires_at: nil },
          headers: owner_headers,
          as: :json
        expect(response).to have_http_status(:created)
        expect(response.parsed_body.fetch("id")).to eq(assignment.id)
        expect(assignment.reload.scan_access_started_at).to eq(start_time + 50.minutes)

        travel_to(start_time + 55.minutes)
        post "/api/v1/organizer/events/#{link_event.id}/scanner_devices/#{door_device.id}/sync",
          params: {
            actions: [
              {
                action_uuid: SecureRandom.uuid, kind: "admit", source: "offline", sequence: 1,
                ticket_id: ticket_reactivated_gap.id, credential_hash: Digest::SHA256.hexdigest(ticket_reactivated_gap.scan_credential),
                manifest_version: manifest_version, occurred_at: (start_time + 35.minutes).iso8601(6)
              },
              {
                action_uuid: SecureRandom.uuid, kind: "admit", source: "offline", sequence: 2,
                ticket_id: ticket_after_reactivation.id, credential_hash: Digest::SHA256.hexdigest(ticket_after_reactivation.scan_credential),
                manifest_version: manifest_version, occurred_at: (start_time + 52.minutes).iso8601(6)
              }
            ]
          },
          headers: door_headers,
          as: :json
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body.dig("results", 0)).to include("result" => "rejected", "reason_code" => "device_authorization_expired")
        expect(ticket_reactivated_gap.reload).to be_issued
        expect(response.parsed_body.dig("results", 1)).to include("result" => "accepted")
        expect(ticket_after_reactivation.reload).to be_checked_in
      end
    end

    it "refuses volunteer offline scans queued during an organizer suspension after admin reinstatement via suspension_lifted_at without locking redemptions" do
      start_time = Time.current.change(usec: 0) - 2.hours
      travel_to(start_time) do
        admin = create(:user, :admin)
        admin_headers = auth_headers(admin)
        local_volunteer = create(:user, email: "vol-suspend-api@example.test")
        suspended_event = create(:event, :published, organizer_profile: profile, starts_at: start_time, ends_at: start_time + 8.hours)
        ticket_type = create(:ticket_type, event: suspended_event)
        order = create(:order, event: suspended_event)
        ticket_during_suspension = create(:ticket, event: suspended_event, order: order, ticket_type: ticket_type)
        ticket_after_reinstatement = create(:ticket, event: suspended_event, order: order, ticket_type: ticket_type)

        post "/api/v1/organizer/events/#{suspended_event.id}/scanner_invite_links",
          params: { label: "Reinstatement Gate" },
          headers: owner_headers,
          as: :json
        expect(response).to have_http_status(:created)
        raw_token = response.parsed_body.fetch("token")

        volunteer_headers = auth_headers(local_volunteer)
        post "/api/v1/scanner_invites/join", params: { token: raw_token }, headers: volunteer_headers, as: :json
        expect(response).to have_http_status(:ok)
        redemption = EventScannerInviteRedemption.find(response.parsed_body.fetch("redemption_id"))
        original_started_at = redemption.scan_access_started_at

        org_volunteer_headers = volunteer_headers.merge("X-Organization-Id" => organization.id.to_s)
        post "/api/v1/organizer/events/#{suspended_event.id}/scanner_devices",
          params: { identifier: "vol-suspend-phone", name: "Reinstatement Gate" },
          headers: org_volunteer_headers
        expect(response).to have_http_status(:created)
        device = ScannerDevice.find(response.parsed_body.fetch("id"))

        get "/api/v1/organizer/events/#{suspended_event.id}/scanner_devices/#{device.id}/manifest",
          headers: org_volunteer_headers
        expect(response).to have_http_status(:ok)
        manifest_version = response.parsed_body.dig("payload", "version")

        # Admin suspends organizer at +20m
        travel_to(start_time + 20.minutes)
        patch "/api/v1/admin/organizer_profiles/#{profile.id}",
          params: { verification_status: "suspended", verification_notes: "Temporary compliance review" },
          headers: admin_headers,
          as: :json
        expect(response).to have_http_status(:ok)

        # Admin reinstates organizer at +50m: stamps profile.suspension_lifted_at with ZERO redemption row locks or updates
        travel_to(start_time + 50.minutes)
        redemption_queries = []
        callback = lambda do |*args|
          sql = args.last[:sql]
          redemption_queries << sql if sql.include?('"event_scanner_invite_redemptions"')
        end
        ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
          patch "/api/v1/admin/organizer_profiles/#{profile.id}",
            params: { verification_status: "verified" },
            headers: admin_headers,
            as: :json
        end
        expect(response).to have_http_status(:ok)
        expect(redemption_queries).to be_empty
        expect(profile.reload.suspension_lifted_at).to eq(start_time + 50.minutes)
        expect(redemption.reload.scan_access_started_at).to eq(original_started_at)

        verification_audit = AuditLog.where(action: "organizer.verification_updated", auditable: profile, organization: organization).order(:id).last
        expect(verification_audit).to be_present
        expect(verification_audit.actor_user_id).to eq(admin.id)
        expect(verification_audit.after_data["suspension_lifted_at"]).to be_present
        expect(AuditLog.where(action: "scanner_invite_link.access_restamped")).not_to exist

        # Syncing a scan queued during suspension (+35m) is refused; post-reinstatement (+55m) succeeds
        travel_to(start_time + 60.minutes)
        post "/api/v1/organizer/events/#{suspended_event.id}/scanner_devices/#{device.id}/sync",
          params: {
            actions: [
              {
                action_uuid: SecureRandom.uuid, kind: "admit", source: "offline", sequence: 1,
                ticket_id: ticket_during_suspension.id, credential_hash: Digest::SHA256.hexdigest(ticket_during_suspension.scan_credential),
                manifest_version: manifest_version, occurred_at: (start_time + 35.minutes).iso8601(6)
              },
              {
                action_uuid: SecureRandom.uuid, kind: "admit", source: "offline", sequence: 2,
                ticket_id: ticket_after_reinstatement.id, credential_hash: Digest::SHA256.hexdigest(ticket_after_reinstatement.scan_credential),
                manifest_version: manifest_version, occurred_at: (start_time + 55.minutes).iso8601(6)
              }
            ]
          },
          headers: org_volunteer_headers,
          as: :json
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body.dig("results", 0)).to include("result" => "rejected", "reason_code" => "device_authorization_expired")
        expect(ticket_during_suspension.reload).to be_issued
        expect(response.parsed_body.dig("results", 1)).to include("result" => "accepted")
        expect(ticket_after_reinstatement.reload).to be_checked_in
      end
    end
  end
end

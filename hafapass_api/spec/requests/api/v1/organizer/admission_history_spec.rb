# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Historical admission authority intervals", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  before do
    @start = Time.current.change(usec: 0) - 4.hours
    travel_to(@start)
    @profile = create(:organizer_profile)
    @event = create(:event, :published, organizer_profile: @profile)
    @staff = create(:user)
    @member = create(:organization_membership, organization: @event.organization, user: @staff, role: :scanner)
    @assignment = create(:event_staff_assignment, organization: @event.organization, event: @event, user: @staff, role: :scanner)
    type = create(:ticket_type, event: @event)
    @tickets = 2.times.map { create(:ticket, event: @event, order: create(:order, event: @event), ticket_type: type) }
    @headers = auth_headers(@profile.user).merge("X-Organization-Id" => @event.organization_id.to_s)
    @staff_headers = auth_headers(@staff).merge("X-Organization-Id" => @event.organization_id.to_s)
    @base = "/api/v1/organizer/events/#{@event.id}"
  end
  after { travel_back }

  def member_update(role: @member.reload.role, expires_at: nil)
    patch "/api/v1/organizer/memberships/#{@member.id}", params: { role: role, expires_at: expires_at }, headers: @headers, as: :json
    expect(response).to have_http_status(:ok)
  end

  def assignment_update(expires_at: nil)
    patch "#{@base}/staff_assignments/#{@assignment.id}", params: { role: "scanner", expires_at: expires_at }, headers: @headers, as: :json
    expect(response).to have_http_status(:ok)
  end

  def download(legacy: false)
    allow(Admissions::HistoricalScanAuthority).to receive(:snapshot).and_return(nil) if legacy
    post "#{@base}/scanner_devices", params: { identifier: "historical-staff", name: "Historical gate" }, headers: @staff_headers
    expect(response).to have_http_status(:created)
    @device = ScannerDevice.find(response.parsed_body.fetch("id"))
    get "#{@base}/scanner_devices/#{@device.id}/manifest", headers: @staff_headers
    expect(response).to have_http_status(:ok)
    @manifest = response.parsed_body
    proof = AuditLog.where(auditable: @device, action: "scanner_device.manifest_downloaded").last!
    expect(proof.after_data.dig("scan_authority", "version")).to eq(1) unless legacy
  end

  def input(at, index: 0, sequence: 1)
    ticket = @tickets[index]
    { action_uuid: "history-#{index}-#{sequence}", kind: "admit", source: "offline", sequence: sequence,
      ticket_id: ticket.id, credential_hash: Digest::SHA256.hexdigest(ticket.scan_credential),
      manifest_version: @manifest.dig("payload", "version"), occurred_at: at.iso8601(6) }
  end

  def import(actions)
    post "#{@base}/scanner_devices/#{@device.id}/recover", params: { actions: actions,
      reason: "Manager independently reviewed original paper gate evidence", window_start: @start.iso8601(6),
      window_end: (Time.current - 1.second).iso8601(6) }, headers: @headers, as: :json
  end

  def retire_and_review
    travel_to(@start + 3.hours + 5.minutes)
    delete "#{@base}/scanner_devices/#{@device.id}", headers: @headers
    expect(response).to have_http_status(:no_content)
    travel_to(@start + 4.hours)
  end

  %w[membership_expiry assignment_expiry last_role legacy_expiry].each do |change|
    it "accepts before #{change}, rejects at/after and preserves its gap across a later re-grant" do
      member_update(role: "manager") if change == "last_role"
      if change == "last_role"
        delete "#{@base}/staff_assignments/#{@assignment.id}", headers: @headers
        expect(response).to have_http_status(:no_content)
      end
      download(legacy: change == "legacy_expiry")
      travel_to(@start + 1.hour)
      boundary = change == "last_role" ? Time.current : @start + 2.hours
      case change
      when "membership_expiry", "legacy_expiry" then member_update(expires_at: boundary.iso8601(6))
      when "assignment_expiry" then assignment_update(expires_at: boundary.iso8601(6))
      when "last_role" then member_update(role: "finance")
      end
      expect(AuditLog.where(action: change == "assignment_expiry" ? "event_staff.updated" : "organization.membership_updated")).to exist
      travel_to(@start + 3.hours)
      change == "assignment_expiry" ? assignment_update : member_update(role: change == "last_role" ? "manager" : "scanner")
      retire_and_review
      # Whole batch is refused before consuming any sequence/check-in, including
      # a valid first entry followed by one in the historical access gap.
      import([input(boundary - 1.second), input(boundary, index: 1, sequence: 2)])
      expect(response).to have_http_status(:unprocessable_entity)
      expect(@event.admission_actions).not_to exist
      expect(@event.tickets.checked_in).not_to exist
      expect(@device.reload.last_sequence).to eq(0)
      [boundary, boundary + 30.minutes].each do |at|
        import([input(at)])
        expect(response).to have_http_status(:unprocessable_entity)
        expect(@device.reload.last_sequence).to eq(0)
      end
      import([input(boundary - 1.second)])
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("results", 0, "result")).to eq("accepted")
      expect(@tickets.first.reload).to be_checked_in
      expect(@device.reload).to be_status_revoked
      import([input(@start + 3.hours + 1.minute, index: 1, sequence: 2)])
      expect(response).to have_http_status(:ok)
      expect(@tickets.last.reload).to be_checked_in
    end
  end

  it "keeps an independent organization grant when a redundant assignment is revoked or expires" do
    member_update(role: "manager")
    download
    travel_to(@start + 1.hour)
    assignment_update(expires_at: (@start + 2.hours).iso8601(6))
    travel_to(@start + 2.hours + 1.minute)
    delete "#{@base}/staff_assignments/#{@assignment.id}", headers: @headers
    expect(response).to have_http_status(:no_content)
    retire_and_review
    import([input(@start + 2.hours + 30.minutes)])
    expect(response).to have_http_status(:ok)
    expect(@tickets.first.reload).to be_checked_in
  end

  it "keeps an independent event grant after an organization manager becomes finance" do
    member_update(role: "manager")
    download
    travel_to(@start + 1.hour)
    member_update(role: "finance")
    retire_and_review
    import([input(@start + 2.hours)])
    expect(response).to have_http_status(:ok)
    expect(@tickets.first.reload).to be_checked_in
  end

  it "fails closed when mutable grants change without immutable history" do
    download
    travel_to(@start + 1.hour)
    @member.update!(role: :finance) # Deliberately bypass the service audit.
    retire_and_review
    import([input(@start + 30.minutes)])
    expect(response).to have_http_status(:unprocessable_entity)
    expect(@event.admission_actions).not_to exist
    expect(@device.reload.last_sequence).to eq(0)
  end
  it "applies a past-dated expiry shortening when the server records it, not retroactively" do
    download
    travel_to(@start + 1.hour)
    member_update(expires_at: (@start + 30.minutes).iso8601(6))
    retire_and_review
    import([input(@start + 1.hour)])
    expect(response).to have_http_status(:unprocessable_entity)
    expect(@device.reload.last_sequence).to eq(0)
    import([input(@start + 59.minutes)])
    expect(response).to have_http_status(:ok)
    expect(@tickets.first.reload).to be_checked_in
  end
  %w[membership assignment legacy].each do |kind|
    it "uses conservative millisecond expiry for persisted sub-ms #{kind} images, shortening and re-grant gaps" do
      original = @start + 5.hours + Rational(123789, 1_000_000)
      @member.update!(expires_at: original)
      @assignment.update!(expires_at: original)
      download(legacy: kind == "legacy")
      proof = AuditLog.where(auditable: @device, action: "scanner_device.manifest_downloaded").last!
      unless kind == "legacy"
        expect(proof.after_data.dig("scan_authority", "memberships", 0, "expires_at")).to eq(original.getutc.iso8601(6))
      end
      travel_to(@start + 1.hour)
      boundary = @start + 2.hours + Rational(456789, 1_000_000)
      kind == "assignment" ? assignment_update(expires_at: boundary.iso8601(6)) : member_update(expires_at: boundary.iso8601(6))
      row = kind == "assignment" ? @assignment.reload : @member.reload
      audit = AuditLog.where(auditable: row, action: kind == "assignment" ? "event_staff.updated" : "organization.membership_updated").last!
      expect(row.expires_at.usec).to eq(456789)
      expect(audit.after_data.fetch("expires_at")).to eq(boundary.getutc.iso8601(3))
      travel_to(@start + 3.hours)
      renewed = @start + 5.hours + Rational(987654, 1_000_000)
      kind == "assignment" ? assignment_update(expires_at: renewed.iso8601(6)) : member_update(expires_at: renewed.iso8601(6))
      retire_and_review
      # Refuse at the truncated deadline, within its sub-ms uncertainty, just
      # beyond the actual expiry, and in the gap before the new grant.
      [boundary - Rational(789, 1_000_000), boundary - Rational(1, 1_000_000), boundary + Rational(1, 1_000_000), @start + 150.minutes].each do |at|
        import([input(at)])
        expect(response).to have_http_status(:unprocessable_entity)
        expect(@device.reload.last_sequence).to eq(0)
        expect(@event.admission_actions).not_to exist
      end
      import([input(boundary - Rational(1, 1000))])
      expect(response).to have_http_status(:ok)
      expect(@tickets.first.reload).to be_checked_in
      import([input(@start + 3.hours + 1.minute, index: 1, sequence: 2)])
      expect(response).to have_http_status(:ok)
      expect(@device.reload).to be_status_revoked
    end
  end

  %w[membership assignment].each do |kind|
    it "accepts role-only #{kind} audits retaining a fractional expiry without manufacturing an expiry change" do
      expiry = @start + 5.hours + Rational(123789, 1_000_000)
      @member.update!(expires_at: expiry)
      @assignment.update!(expires_at: expiry)
      download
      travel_to(@start + 1.hour)
      if kind == "membership"
        member_update(role: "manager", expires_at: expiry.iso8601(6))
      else
        patch "#{@base}/staff_assignments/#{@assignment.id}", params: { role: "manager", expires_at: expiry.iso8601(6) }, headers: @headers, as: :json
        expect(response).to have_http_status(:ok)
        audit = AuditLog.where(auditable: @assignment, action: "event_staff.updated").last!
        expect(audit.before_data).not_to have_key("expires_at")
        expect(audit.after_data.fetch("expires_at")).to eq(expiry.getutc.iso8601(3))
      end
      retire_and_review
      import([input(@start + 30.minutes), input(@start + 2.hours, index: 1, sequence: 2)])
      expect(response).to have_http_status(:ok)
      expect(@tickets.map { |ticket| ticket.reload.status }).to eq(%w[checked_in checked_in])
    end
  end

  it "preserves a grant gap before a newly created fractional-expiry assignment" do
    member_update(role: "manager")
    delete "#{@base}/staff_assignments/#{@assignment.id}", headers: @headers
    expect(response).to have_http_status(:no_content)
    download
    travel_to(@start + 1.hour)
    member_update(role: "finance")
    travel_to(@start + 2.hours)
    expiry = @start + 3.hours + Rational(987654, 1_000_000)
    post "#{@base}/staff_assignments", params: { user_id: @staff.id, role: "manager", expires_at: expiry.iso8601(6) }, headers: @headers, as: :json
    expect(response).to have_http_status(:created)
    retire_and_review
    import([input(@start + 90.minutes)])
    expect(response).to have_http_status(:unprocessable_entity)
    expect(@event.admission_actions).not_to exist
    import([input(expiry + Rational(1, 1_000_000))])
    expect(response).to have_http_status(:unprocessable_entity)
    expect(@device.reload.last_sequence).to eq(0)
    import([input(@start + 150.minutes)])
    expect(response).to have_http_status(:ok)
    expect(@tickets.first.reload).to be_checked_in
  end

  it "replays organization ownership transfer audits during manager journal recovery for both previous and new owners" do
    member_update(role: "manager")
    delete "#{@base}/staff_assignments/#{@assignment.id}", headers: @headers
    expect(response).to have_http_status(:no_content)
    download

    travel_to(@start + 1.hour)
    OrganizationTeam.transfer_ownership!(organization: @event.organization, to_membership: @member.reload, actor: @profile.user)
    expect(@member.reload).to be_owner
    expect(@event.organization.organization_memberships.find_by!(user: @profile.user)).to be_manager

    retire_and_review
    # Both pre-transfer (manager) and post-transfer (owner) offline scans recover cleanly
    import([input(@start + 30.minutes), input(@start + 2.hours, index: 1, sequence: 2)])
    expect(response).to have_http_status(:ok), response.body
    expect(@tickets.map { |ticket| ticket.reload.status }).to eq(%w[checked_in checked_in])
  end

  it "replays ownership transfer for a previous owner demoted to manager and enforces pre-transfer finance gap" do
    # Previous owner device spanning ownership transfer
    post "#{@base}/scanner_devices", params: { identifier: "prev-owner-phone", name: "Owner Gate" }, headers: @headers
    expect(response).to have_http_status(:created)
    owner_device = ScannerDevice.find(response.parsed_body.fetch("id"))
    get "#{@base}/scanner_devices/#{owner_device.id}/manifest", headers: @headers
    expect(response).to have_http_status(:ok)
    @manifest = response.parsed_body

    # Staff starts as manager (long lease), downloads manifest, is demoted to finance at +30m (gap),
    # and later receives ownership via transfer at +60m (regains :scan).
    member_update(role: "manager")
    delete "#{@base}/staff_assignments/#{@assignment.id}", headers: @headers
    expect(response).to have_http_status(:no_content)
    download

    travel_to(@start + 30.minutes)
    member_update(role: "finance")

    travel_to(@start + 1.hour)
    OrganizationTeam.transfer_ownership!(organization: @event.organization, to_membership: @member.reload, actor: @profile.user)

    travel_to(@start + 3.hours + 5.minutes)
    delete "#{@base}/scanner_devices/#{owner_device.id}", headers: @headers
    expect(response).to have_http_status(:no_content)
    delete "#{@base}/scanner_devices/#{@device.id}", headers: @headers
    expect(response).to have_http_status(:no_content)
    travel_to(@start + 4.hours)

    # Gap scan for the member while they were finance (+30m..+60m) is rejected
    import([input(@start + 45.minutes)])
    expect(response).to have_http_status(:unprocessable_entity)
    expect(@tickets.first.reload).to be_issued

    # Post-transfer scan (+90m) for the newly promoted owner succeeds
    import([input(@start + 90.minutes)])
    expect(response).to have_http_status(:ok), response.body
    expect(@tickets.first.reload).to be_checked_in

    # Previous owner (owner -> manager) recovers post-transfer scan too
    @device = owner_device
    import([input(@start + 2.hours, index: 1, sequence: 1)])
    expect(response).to have_http_status(:ok), response.body
    expect(@tickets.last.reload).to be_checked_in
  end

  it "replays legacy-format ownership_transferred audits (without role/status/expires_at keys) against v1 snapshots" do
    member_update(role: "manager")
    delete "#{@base}/staff_assignments/#{@assignment.id}", headers: @headers
    expect(response).to have_http_status(:no_content)
    download

    travel_to(@start + 1.hour)
    OrganizationTeam.transfer_ownership!(organization: @event.organization, to_membership: @member.reload, actor: @profile.user)
    transfer_audit = AuditLog.where(organization: @event.organization, action: "organization.ownership_transferred").last!
    # Emulate a pre-enrichment ownership_transferred row (only membership_id, user_id, email)
    legacy_before = {
      "owners" => transfer_audit.before_data.fetch("owners").map { |row| row.slice("membership_id", "user_id", "email") },
      "new_owner" => transfer_audit.before_data.fetch("new_owner").slice("membership_id", "user_id", "email")
    }
    legacy_after = {
      "owner" => transfer_audit.after_data.fetch("owner").slice("membership_id", "user_id", "email"),
      "previous_owners_now" => "manager"
    }
    AuditLog.redact!(AuditLog.where(id: transfer_audit.id), before_data: legacy_before, after_data: legacy_after)

    retire_and_review
    import([input(@start + 30.minutes), input(@start + 2.hours, index: 1, sequence: 2)])
    expect(response).to have_http_status(:ok), response.body
    expect(@tickets.map { |ticket| ticket.reload.status }).to eq(%w[checked_in checked_in])
  end

  it "fails closed with a clear manager-facing reason for a legacy snapshot-less download spanning a legacy ownership_transferred audit" do
    member_update(role: "manager")
    delete "#{@base}/staff_assignments/#{@assignment.id}", headers: @headers
    expect(response).to have_http_status(:no_content)
    download(legacy: true)

    travel_to(@start + 1.hour)
    OrganizationTeam.transfer_ownership!(organization: @event.organization, to_membership: @member.reload, actor: @profile.user)
    transfer_audit = AuditLog.where(organization: @event.organization, action: "organization.ownership_transferred").last!
    # Emulate a pre-enrichment ownership_transferred row (only membership_id, user_id, email)
    legacy_before = {
      "owners" => transfer_audit.before_data.fetch("owners").map { |row| row.slice("membership_id", "user_id", "email") },
      "new_owner" => transfer_audit.before_data.fetch("new_owner").slice("membership_id", "user_id", "email")
    }
    legacy_after = {
      "owner" => transfer_audit.after_data.fetch("owner").slice("membership_id", "user_id", "email"),
      "previous_owners_now" => "manager"
    }
    AuditLog.redact!(AuditLog.where(id: transfer_audit.id), before_data: legacy_before, after_data: legacy_after)

    retire_and_review
    import([input(@start + 30.minutes)])
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body.fetch("error")).to include("Legacy ownership transfer audit omits the incoming owner's prior role")
    expect(response.parsed_body.fetch("error")).to include("manifest download snapshot")
    expect(response.parsed_body.fetch("error")).to include("manual investigation")
    expect(@event.admission_actions).not_to exist
    expect(@event.tickets.checked_in).not_to exist
    expect(@device.reload.last_sequence).to eq(0)
  end

  it "continues to a newer v1 download candidate when an earlier legacy snapshot-less download cannot replay a legacy transfer" do
    member_update(role: "manager")
    delete "#{@base}/staff_assignments/#{@assignment.id}", headers: @headers
    expect(response).to have_http_status(:no_content)
    download

    # Strip the snapshot from the first download so it behaves as a legacy snapshot-less download
    first_download = AuditLog.where(auditable: @device, action: "scanner_device.manifest_downloaded").last!
    AuditLog.redact!(
      AuditLog.where(id: first_download.id),
      after_data: first_download.after_data.except("scan_authority")
    )

    travel_to(@start + 30.minutes)
    OrganizationTeam.transfer_ownership!(organization: @event.organization, to_membership: @member.reload, actor: @profile.user)
    transfer_audit = AuditLog.where(organization: @event.organization, action: "organization.ownership_transferred").last!
    legacy_before = {
      "owners" => transfer_audit.before_data.fetch("owners").map { |row| row.slice("membership_id", "user_id", "email") },
      "new_owner" => transfer_audit.before_data.fetch("new_owner").slice("membership_id", "user_id", "email")
    }
    legacy_after = {
      "owner" => transfer_audit.after_data.fetch("owner").slice("membership_id", "user_id", "email"),
      "previous_owners_now" => "manager"
    }
    AuditLog.redact!(AuditLog.where(id: transfer_audit.id), before_data: legacy_before, after_data: legacy_after)

    # A second v1 download of the same manifest version happens after the transfer
    travel_to(@start + 45.minutes)
    second_download = AuditLog.create!(
      action: "scanner_device.manifest_downloaded",
      auditable: @device,
      actor_user: @staff,
      organization: @event.organization,
      event: @event,
      occurred_at: Time.current,
      after_data: {
        "manifest_version" => @manifest.dig("payload", "version"),
        "downloaded_at" => Time.current.iso8601(6),
        "lease_expires_at" => @device.authorization_expires_at.iso8601(6),
        "scan_authority" => Admissions::HistoricalScanAuthority.snapshot(@device)
      }
    )
    expect(second_download).to be_persisted

    retire_and_review
    # Scan at +60m is covered by the newer v1 download even though the earlier legacy download raises SyncError
    import([input(@start + 60.minutes)])
    expect(response).to have_http_status(:ok), response.body
    expect(@tickets.first.reload).to be_checked_in
  end
end

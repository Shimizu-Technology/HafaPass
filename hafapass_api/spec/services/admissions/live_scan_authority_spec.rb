# frozen_string_literal: true

require "rails_helper"

RSpec.describe Admissions::LiveScanAuthority do
  include ActiveSupport::Testing::TimeHelpers

  let(:start_time) { Time.current.change(usec: 0) - 3.hours }

  it "tracks scan_access_started_at on non-scan -> scan transitions, reactivations, and expiry restores while preserving scan -> scan continuity" do
    travel_to(start_time) do
      profile = create(:organizer_profile)
      org = profile.organization
      owner = profile.user
      event = create(:event, :published, organizer_profile: profile, starts_at: start_time, ends_at: start_time + 8.hours)

      owner_membership = org.organization_memberships.find_by!(user: owner)
      expect(owner_membership.scan_access_started_at).to be_within(1.second).of(start_time)

      staff = create(:user, email: "staff-transitions@example.com")
      membership = create(:organization_membership, organization: org, user: staff, role: :manager, status: :active, accepted_at: start_time)
      expect(membership.scan_access_started_at).to eq(start_time)

      # Role flip manager -> finance -> manager updates scan_access_started_at on restore
      travel_to(start_time + 30.minutes)
      OrganizationTeam.change_role!(membership: membership, role: "finance", actor: owner)
      expect(membership.reload.scan_access_started_at).to eq(start_time)

      travel_to(start_time + 60.minutes)
      OrganizationTeam.change_role!(membership: membership, role: "manager", actor: owner)
      expect(membership.reload.scan_access_started_at).to eq(start_time + 60.minutes)

      # Ownership transfer (manager -> owner, owner -> manager) preserves continuity on both rows
      travel_to(start_time + 75.minutes)
      OrganizationTeam.transfer_ownership!(organization: org, to_membership: membership, actor: owner)
      expect(membership.reload).to be_owner
      expect(membership.scan_access_started_at).to eq(start_time + 60.minutes)
      expect(owner_membership.reload).to be_manager
      expect(owner_membership.scan_access_started_at).to be_within(1.second).of(start_time)

      # EventStaffAssignment reactivation resets scan_access_started_at while created_at stays old
      door_user = create(:user)
      create(:organization_membership, organization: org, user: door_user, role: :scanner, status: :active, accepted_at: start_time)
      assignment = create(:event_staff_assignment, organization: org, event: event, user: door_user, role: :scanner)
      original_created_at = assignment.created_at
      expect(assignment.scan_access_started_at).to eq(start_time + 75.minutes)

      # Scan -> scan role change preserves continuity
      travel_to(start_time + 80.minutes)
      assignment.update!(role: :scanner_lead)
      expect(assignment.reload.scan_access_started_at).to eq(start_time + 75.minutes)

      # Revocation clears scan_access_started_at; reactivation sets it to reactivation time
      travel_to(start_time + 90.minutes)
      assignment.update!(status: :revoked)
      expect(assignment.reload.scan_access_started_at).to be_nil

      travel_to(start_time + 120.minutes)
      assignment.update!(status: :active)
      expect(assignment.reload.created_at).to eq(original_created_at)
      expect(assignment.scan_access_started_at).to eq(start_time + 120.minutes)

      # Expiry followed by renewal resets scan_access_started_at
      travel_to(start_time + 125.minutes)
      assignment.update!(expires_at: start_time + 130.minutes)
      expect(assignment.reload.scan_access_started_at).to eq(start_time + 120.minutes)

      travel_to(start_time + 140.minutes)
      assignment.update!(expires_at: nil)
      expect(assignment.reload.scan_access_started_at).to eq(start_time + 140.minutes)
    end
  end

  it "fails closed when scan_access_started_at is null or when a redemption is revoked" do
    travel_to(start_time) do
      profile = create(:organizer_profile)
      org = profile.organization
      event = create(:event, :published, organizer_profile: profile, starts_at: start_time, ends_at: start_time + 8.hours)
      staff = create(:user)
      membership = create(:organization_membership, organization: org, user: staff, role: :manager, status: :active, accepted_at: start_time)
      device = create(:scanner_device, organization: org, event: event, user: staff)

      # Simulate a legacy/unbackfilled null scan_access_started_at
      OrganizationMembership.where(id: membership.id).update_all(scan_access_started_at: nil)
      membership.reload

      authority = described_class.new(
        actor: staff,
        organization: org,
        event: event,
        memberships: [membership],
        assignments: [],
        redemptions: []
      )
      expect(authority.allowed_scan_at?(at: start_time + 5.minutes, device: device)).to be(false)

      # Revoked volunteer link redemption never authorizes live sync even for an earlier timestamp
      volunteer = create(:user)
      link, raw_token = ScannerInvites::Manager.create!(event: event, actor: profile.user)
      joined = ScannerInvites::Manager.join!(token: raw_token, user: volunteer)
      redemption = joined.fetch(:redemption)
      vol_device = create(:scanner_device, organization: org, event: event, user: volunteer)

      travel_to(start_time + 20.minutes)
      ScannerInvites::Manager.revoke_volunteer!(link: link, redemption_id: redemption.id, actor: profile.user)
      redemption.reload
      expect(redemption.scan_access_started_at).to be_nil

      revoked_authority = described_class.new(
        actor: volunteer,
        organization: org,
        event: event,
        memberships: [],
        assignments: [],
        redemptions: [redemption]
      )
      expect(revoked_authority.allowed_scan_at?(at: start_time + 5.minutes, device: vol_device)).to be(false)
    end
  end
end

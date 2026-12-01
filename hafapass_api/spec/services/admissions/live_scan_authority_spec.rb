# frozen_string_literal: true

require "rails_helper"

RSpec.describe Admissions::LiveScanAuthority do
  include ActiveSupport::Testing::TimeHelpers

  let(:start_time) { Time.current.change(usec: 0) - 3.hours }

  it "tracks scan_access_started_at and active_since across role flips, reactivations, expiry restores, and ownership transfers" do
    travel_to(start_time) do
      profile = create(:organizer_profile)
      org = profile.organization
      owner = profile.user
      event = create(:event, :published, organizer_profile: profile, starts_at: start_time, ends_at: start_time + 8.hours)

      owner_membership = org.organization_memberships.find_by!(user: owner)
      expect(owner_membership.active_since).to be_within(1.second).of(start_time)
      expect(owner_membership.scan_access_started_at).to be_within(1.second).of(start_time)

      staff = create(:user, email: "staff-transitions@example.com")
      membership = create(:organization_membership, organization: org, user: staff, role: :manager, status: :active, accepted_at: start_time)
      expect(membership.active_since).to eq(start_time)
      expect(membership.scan_access_started_at).to eq(start_time)

      # Role flip manager -> finance -> manager clears and resets scan_access_started_at while keeping active_since continuous
      travel_to(start_time + 30.minutes)
      OrganizationTeam.change_role!(membership: membership, role: "finance", actor: owner)
      expect(membership.reload.active_since).to eq(start_time)
      expect(membership.scan_access_started_at).to be_nil

      travel_to(start_time + 60.minutes)
      OrganizationTeam.change_role!(membership: membership, role: "manager", actor: owner)
      expect(membership.reload.active_since).to eq(start_time)
      expect(membership.scan_access_started_at).to eq(start_time + 60.minutes)

      # Ownership transfer (manager -> owner, owner -> manager) preserves continuity on both rows
      travel_to(start_time + 75.minutes)
      OrganizationTeam.transfer_ownership!(organization: org, to_membership: membership, actor: owner)
      expect(membership.reload).to be_owner
      expect(membership.active_since).to eq(start_time)
      expect(membership.scan_access_started_at).to eq(start_time + 60.minutes)
      expect(owner_membership.reload).to be_manager
      expect(owner_membership.active_since).to be_within(1.second).of(start_time)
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

  it "evaluates assignment continuity separately from org-role promotion while still blocking membership expiry gaps" do
    travel_to(start_time) do
      profile = create(:organizer_profile)
      org = profile.organization
      owner = profile.user
      event = create(:event, :published, organizer_profile: profile, starts_at: start_time, ends_at: start_time + 8.hours)

      assigned_staff = create(:user, email: "finance-assigned@example.com")
      assigned_membership = create(:organization_membership, organization: org, user: assigned_staff,
        role: :finance, status: :active, accepted_at: start_time)
      expect(assigned_membership.active_since).to eq(start_time)
      expect(assigned_membership.scan_access_started_at).to be_nil

      travel_to(start_time + 10.minutes)
      assignment = create(:event_staff_assignment, organization: org, event: event, user: assigned_staff, role: :scanner)
      assigned_device = create(:scanner_device, organization: org, event: event, user: assigned_staff)

      unassigned_staff = create(:user, email: "finance-unassigned@example.com")
      unassigned_membership = create(:organization_membership, organization: org, user: unassigned_staff,
        role: :finance, status: :active, accepted_at: start_time)
      unassigned_device = create(:scanner_device, organization: org, event: event, user: unassigned_staff)

      # Both are promoted from finance -> manager at +40m
      travel_to(start_time + 40.minutes)
      OrganizationTeam.change_role!(membership: assigned_membership, role: "manager", actor: owner)
      OrganizationTeam.change_role!(membership: unassigned_membership, role: "manager", actor: owner)
      expect(assigned_membership.reload.active_since).to eq(start_time)
      expect(assigned_membership.scan_access_started_at).to eq(start_time + 40.minutes)
      expect(unassigned_membership.reload.active_since).to eq(start_time)
      expect(unassigned_membership.scan_access_started_at).to eq(start_time + 40.minutes)

      # Pre-promotion scan at +25m: accepted for continuously assigned staff, rejected without assignment
      assigned_authority = described_class.new(
        actor: assigned_staff, organization: org, event: event,
        memberships: [assigned_membership], assignments: [assignment], redemptions: []
      )
      expect(assigned_authority.allowed_scan_at?(at: start_time + 25.minutes, device: assigned_device)).to be(true)
      expect(assigned_authority.allowed_scan_at?(at: start_time + 5.minutes, device: assigned_device)).to be(false)

      unassigned_authority = described_class.new(
        actor: unassigned_staff, organization: org, event: event,
        memberships: [unassigned_membership], assignments: [], redemptions: []
      )
      expect(unassigned_authority.allowed_scan_at?(at: start_time + 25.minutes, device: unassigned_device)).to be(false)
      expect(unassigned_authority.allowed_scan_at?(at: start_time + 45.minutes, device: unassigned_device)).to be(true)

      # Membership expiry followed by restore resets active_since so even an untouched assignment cannot bridge the gap
      OrganizationTeam.change_role!(membership: assigned_membership, role: "finance", actor: owner, expires_at: start_time + 50.minutes)
      travel_to(start_time + 70.minutes)
      OrganizationTeam.change_role!(membership: assigned_membership, role: "finance", actor: owner, expires_at: nil)
      expect(assigned_membership.reload.active_since).to eq(start_time + 70.minutes)

      post_expiry_authority = described_class.new(
        actor: assigned_staff, organization: org, event: event,
        memberships: [assigned_membership], assignments: [assignment], redemptions: []
      )
      expect(post_expiry_authority.allowed_scan_at?(at: start_time + 60.minutes, device: assigned_device)).to be(false)
      expect(post_expiry_authority.allowed_scan_at?(at: start_time + 75.minutes, device: assigned_device)).to be(true)
    end
  end

  it "computes rolling-deploy fallback timestamps in memory for currently-effective rows and fails closed for non-effective rows" do
    travel_to(start_time) do
      profile = create(:organizer_profile, :verified)
      org = profile.organization
      event = create(:event, :published, organizer_profile: profile, starts_at: start_time, ends_at: start_time + 8.hours)

      # Simulate old-code membership write leaving both scan_access_started_at and active_since NULL
      staff = create(:user)
      membership = create(:organization_membership, organization: org, user: staff, role: :manager, status: :active, accepted_at: start_time + 5.minutes)
      device = create(:scanner_device, organization: org, event: event, user: staff)
      OrganizationMembership.where(id: membership.id).update_all(scan_access_started_at: nil, active_since: nil)
      membership.reload

      authority = described_class.new(
        actor: staff, organization: org, event: event,
        memberships: [membership], assignments: [], redemptions: []
      )
      expect(authority.allowed_scan_at?(at: start_time + 10.minutes, device: device)).to be(true)
      expect(authority.allowed_scan_at?(at: start_time + 2.minutes, device: device)).to be(false)

      # Non-effective (expired) membership still fails closed even with fallback evidence present
      OrganizationMembership.where(id: membership.id).update_all(expires_at: start_time + 8.minutes)
      membership.reload
      expired_authority = described_class.new(
        actor: staff, organization: org, event: event,
        memberships: [membership], assignments: [], redemptions: []
      )
      expect(expired_authority.allowed_scan_at?(at: start_time + 6.minutes, device: device, now: start_time + 15.minutes)).to be(false)

      # Simulate old-code assignment write leaving scan_access_started_at NULL
      door_user = create(:user)
      door_membership = create(:organization_membership, organization: org, user: door_user, role: :scanner, status: :active, accepted_at: start_time)
      travel_to(start_time + 10.minutes)
      assignment = create(:event_staff_assignment, organization: org, event: event, user: door_user, role: :scanner)
      door_device = create(:scanner_device, organization: org, event: event, user: door_user)
      OrganizationMembership.where(id: door_membership.id).update_all(active_since: nil)
      EventStaffAssignment.where(id: assignment.id).update_all(scan_access_started_at: nil)

      door_authority = described_class.new(
        actor: door_user, organization: org, event: event,
        memberships: [door_membership.reload], assignments: [assignment.reload], redemptions: []
      )
      expect(door_authority.allowed_scan_at?(at: start_time + 15.minutes, device: door_device)).to be(true)
      expect(door_authority.allowed_scan_at?(at: start_time + 5.minutes, device: door_device)).to be(false)

      # Simulate old-code volunteer link redemption leaving scan_access_started_at NULL, then revoke
      volunteer = create(:user)
      link, raw_token = ScannerInvites::Manager.create!(event: event, actor: profile.user)
      joined = ScannerInvites::Manager.join!(token: raw_token, user: volunteer)
      redemption = joined.fetch(:redemption)
      vol_device = create(:scanner_device, organization: org, event: event, user: volunteer)
      EventScannerInviteRedemption.where(id: redemption.id).update_all(scan_access_started_at: nil)
      redemption.reload

      vol_authority = described_class.new(
        actor: volunteer, organization: org, event: event,
        memberships: [], assignments: [], redemptions: [redemption]
      )
      expect(vol_authority.allowed_scan_at?(at: start_time + 15.minutes, device: vol_device)).to be(true)
      expect(vol_authority.allowed_scan_at?(at: start_time + 5.minutes, device: vol_device)).to be(false)

      # Revoked volunteer link redemption never authorizes live sync even for an earlier timestamp
      travel_to(start_time + 20.minutes)
      ScannerInvites::Manager.revoke_volunteer!(link: link, redemption_id: redemption.id, actor: profile.user)
      redemption.reload
      expect(redemption.scan_access_started_at).to be_nil

      revoked_authority = described_class.new(
        actor: volunteer, organization: org, event: event,
        memberships: [], assignments: [], redemptions: [redemption]
      )
      expect(revoked_authority.allowed_scan_at?(at: start_time + 15.minutes, device: vol_device)).to be(false)
    end
  end

  it "enforces users.admin_since for platform-admin bypass while falling through to uninterrupted org grants" do
    travel_to(start_time) do
      profile = create(:organizer_profile)
      org = profile.organization
      event = create(:event, :published, organizer_profile: profile, starts_at: start_time, ends_at: start_time + 8.hours)

      admin = create(:user, :admin)
      expect(admin.admin_since).to eq(start_time)
      device = create(:scanner_device, organization: org, event: event, user: admin)

      # Demote at +20m, re-promote at +50m
      travel_to(start_time + 20.minutes)
      admin.update!(role: :attendee)
      expect(admin.reload.admin_since).to be_nil

      travel_to(start_time + 50.minutes)
      admin.update!(role: :admin)
      expect(admin.reload.admin_since).to eq(start_time + 50.minutes)

      # Admin-only bypass rejects scans during the demoted interval (+35m) and accepts post-repromotion (+55m)
      admin_only_authority = described_class.new(
        actor: admin, organization: org, event: event,
        memberships: [], assignments: [], redemptions: []
      )
      expect(admin_only_authority.allowed_scan_at?(at: start_time + 35.minutes, device: device)).to be(false)
      expect(admin_only_authority.allowed_scan_at?(at: start_time + 55.minutes, device: device)).to be(true)

      # If the user also held an uninterrupted org manager membership since start_time, that grant still passes
      continuous_membership = create(:organization_membership, organization: org, user: admin,
        role: :manager, status: :active, accepted_at: start_time)
      dual_authority = described_class.new(
        actor: admin, organization: org, event: event,
        memberships: [continuous_membership], assignments: [], redemptions: []
      )
      expect(dual_authority.allowed_scan_at?(at: start_time + 35.minutes, device: device)).to be(true)
    end
  end

  it "sets authorization_started_at on new scanner devices and rejects scans timestamped before device registration" do
    travel_to(start_time) do
      profile = create(:organizer_profile)
      org = profile.organization
      event = create(:event, :published, organizer_profile: profile, starts_at: start_time, ends_at: start_time + 8.hours)
      staff = create(:user)
      membership = create(:organization_membership, organization: org, user: staff, role: :manager, status: :active, accepted_at: start_time)

      travel_to(start_time + 30.minutes)
      device = Admissions::DeviceRegistrar.call(event: event, user: staff, identifier: "new-start-phone", name: "North Gate")
      expect(device.authorization_started_at).to eq(start_time + 30.minutes)

      authority = described_class.new(
        actor: staff, organization: org, event: event,
        memberships: [membership], assignments: [], redemptions: []
      )
      expect(authority.allowed_scan_at?(at: start_time + 15.minutes, device: device)).to be(false)
      expect(authority.allowed_scan_at?(at: start_time + 35.minutes, device: device)).to be(true)

      # Even if authorization_started_at is NULL (pre-deploy row), created_at lower bound still applies
      ScannerDevice.where(id: device.id).update_all(authorization_started_at: nil)
      device.reload
      expect(authority.allowed_scan_at?(at: start_time + 15.minutes, device: device)).to be(false)
      expect(authority.allowed_scan_at?(at: start_time + 35.minutes, device: device)).to be(true)
    end
  end
end

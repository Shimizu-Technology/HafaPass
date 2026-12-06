# frozen_string_literal: true

require "rails_helper"

RSpec.describe OrganizationAuthorization do
  ALL_PERMISSIONS = described_class::PERMISSIONS.values.flatten.uniq.freeze

  let(:profile) { create(:organizer_profile) }
  let(:organization) { profile.organization }
  let(:event) { create(:event, organizer_profile: profile) }

  described_class::PERMISSIONS.each do |role, expected_permissions|
    it "enforces the #{role} role permission matrix" do
      user = create(:user)
      create(:organization_membership, organization: organization, user: user, role: role)
      if described_class::ASSIGNMENT_REQUIRED_ROLES.include?(role.to_s)
        create(:event_staff_assignment, organization: organization, event: event, user: user, role: role)
      end

      ALL_PERMISSIONS.each do |permission|
        expected = expected_permissions.include?(permission)
        expect(described_class.allowed?(user: user, organization: organization, permission: permission, event: event))
          .to eq(expected), "expected #{role} #{permission} to be #{expected}"
      end
    end
  end

  it "limits assignment-based roles to their assigned events" do
    user = create(:user)
    membership = create(:organization_membership, organization: organization, user: user, role: :scanner)
    assigned_event = event
    other_event = create(:event, organizer_profile: profile)
    create(:event_staff_assignment, organization: organization, event: assigned_event, user: user, role: :scanner)

    expect(described_class.allowed?(user: user, organization: organization, permission: :scan, event: assigned_event)).to be(true)
    expect(described_class.allowed?(user: user, organization: organization, permission: :scan, event: other_event)).to be(false)
    expect(described_class.accessible_events(user: user, organization: organization)).to contain_exactly(assigned_event)

    membership.update!(expires_at: 1.minute.ago)
    expect(described_class.accessible_events(user: user, organization: organization)).to be_empty
  end

  it "never authorizes an event belonging to another organization" do
    user = create(:user)
    create(:organization_membership, organization: organization, user: user, role: :owner)
    other_event = create(:event)

    expect(described_class.allowed?(user: user, organization: organization, permission: :manage_events,
      event: other_event)).to be(false)
  end

  describe ".org_wide_event_viewer?" do
    it "allows admin and org-wide roles while excluding assignment-scoped roles and expired memberships" do
      admin = create(:user, :admin)
      expect(described_class.org_wide_event_viewer?(user: admin, organization: organization)).to be(true)

      %i[owner manager finance marketer].each do |role|
        user = create(:user)
        create(:organization_membership, organization: organization, user: user, role: role)
        expect(described_class.org_wide_event_viewer?(user: user, organization: organization)).to be(true)
      end

      %i[scanner box_office].each do |role|
        user = create(:user)
        create(:organization_membership, organization: organization, user: user, role: role)
        expect(described_class.org_wide_event_viewer?(user: user, organization: organization)).to be(false)
      end

      expired_user = create(:user)
      create(:organization_membership, organization: organization, user: expired_user, role: :finance, expires_at: 1.minute.ago)
      expect(described_class.org_wide_event_viewer?(user: expired_user, organization: organization)).to be(false)
    end
  end

  it "disables platform admin bypass when allow_platform_admin: false is passed" do
    admin = create(:user, :admin)
    expect(described_class.allowed?(user: admin, organization: organization, permission: :manage_events, event: event)).to be(true)
    expect(described_class.allowed?(user: admin, organization: organization, permission: :manage_events,
      event: event, allow_platform_admin: false)).to be(false)

    create(:organization_membership, organization: organization, user: admin, role: :manager, status: :active)
    expect(described_class.allowed?(user: admin, organization: organization, permission: :manage_events,
      event: event, allow_platform_admin: false)).to be(true)
  end
end

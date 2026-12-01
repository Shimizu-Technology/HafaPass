# frozen_string_literal: true

class OrganizationContext
  def self.resolve(user:, requested_id: nil, allow_scanner_link: false)
    return Organization.find_by(id: requested_id) if user.admin? && requested_id.present?

    memberships = user.organization_memberships.effective.includes(:organization).order(:id)
    membership = requested_id.present? ? memberships.find_by(organization_id: requested_id) : memberships.first
    return membership.organization if membership

    return nil unless allow_scanner_link

    revoked_org_ids = user.organization_memberships.status_revoked.select(:organization_id)
    redemptions = user.event_scanner_invite_redemptions.effective
      .where.not(organization_id: revoked_org_ids)
      .includes(:organization, event: [:organization, :organizer_profile])
      .order(:id)
    redemptions = redemptions.where(organization_id: requested_id) if requested_id.present?
    redemption = redemptions.find { |entry| ScannerInvites::Manager.event_eligible_for_link?(entry.event) }
    redemption&.organization
  end
end

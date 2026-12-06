# frozen_string_literal: true

module RosterImports
  # Authorization boundary for private roster previews, configuration, bulk commit,
  # replay, pause/resume/cancel, manual pre-event/door issuance, and participant reads.
  #
  # Requires an explicit active organization owner or event-authorized manager role
  # (satisfying both :manage_events and :manage_inventory on the target event).
  # Platform admins WITHOUT an explicit org owner or event-authorized manager role
  # are refused (no platform_admin bypass), as are box-office-only, scanner lead,
  # scanner, finance-only, marketer, revoked, and wrong-event staff.
  module Authorization
    module_function

    def can_issue?(user:, organization:, event:, at: Time.current)
      return false if user.nil? || organization.nil? || event.nil?
      return false unless event.organization_id == organization.id

      auth = OrganizationAuthorization.new(
        user: user,
        organization: organization,
        event: event,
        at: at,
        allow_platform_admin: false
      )
      auth.allowed?(:manage_events) && auth.allowed?(:manage_inventory)
    end

    def can_preview?(user:, organization:, event:, at: Time.current)
      can_issue?(user: user, organization: organization, event: event, at: at)
    end
  end
end

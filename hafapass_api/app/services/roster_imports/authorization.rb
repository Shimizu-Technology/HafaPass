# frozen_string_literal: true

module RosterImports
  # Authorization boundary for roster configuration, bulk commit, replay,
  # pause/resume, and manual pre-event/door issuance.
  #
  # Current organization owners and event-authorized managers satisfy both
  # :manage_events and :manage_inventory on the target event. Box-office-only,
  # scanner lead, scanner, finance-only, marketer, revoked, and wrong-event
  # staff are refused.
  module Authorization
    module_function

    def can_issue?(user:, organization:, event:, at: Time.current)
      return false if user.nil? || organization.nil? || event.nil?
      return false unless event.organization_id == organization.id

      auth = OrganizationAuthorization.new(user: user, organization: organization, event: event, at: at)
      auth.allowed?(:manage_events) && auth.allowed?(:manage_inventory)
    end
  end
end

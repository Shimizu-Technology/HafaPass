# frozen_string_literal: true

class OrganizationAuthorization
  UNSET = Object.new.freeze

  PERMISSIONS = {
    owner: %i[manage_organization manage_members manage_payout_settings view_events manage_events edit_event_content
      manage_inventory manage_staff manage_scanner_invites view_attendees manage_attendees manage_marketing box_office scan override_re_entry
      view_finance manage_finance refund payout view_activity_all view_activity_events view_activity_finance],
    manager: %i[view_events manage_events edit_event_content manage_inventory manage_staff manage_scanner_invites view_attendees view_finance
      manage_attendees manage_marketing box_office scan override_re_entry view_activity_events],
    finance: %i[view_events view_finance manage_finance refund payout view_activity_finance],
    marketer: %i[view_events edit_event_content manage_marketing],
    box_office: %i[view_events view_attendees manage_attendees box_office scan override_re_entry],
    scanner: %i[view_events scan]
  }.freeze

  EVENT_ASSIGNMENT_PERMISSIONS = {
    manager: PERMISSIONS.fetch(:manager),
    box_office: PERMISSIONS.fetch(:box_office),
    scanner: PERMISSIONS.fetch(:scanner),
    scanner_lead: %i[view_events scan override_re_entry manage_scanner_invites]
  }.freeze

  # Event-scoped volunteer scanner invite grants confer only check-in access
  # for the single event they belong to—never organization-wide permissions.
  SCANNER_INVITE_PERMISSIONS = %i[view_events scan].freeze

  DOOR_PERMISSIONS = %i[box_office scan override_re_entry manage_scanner_invites].freeze
  ASSIGNMENT_REQUIRED_ROLES = %w[box_office scanner].freeze

  def self.permissions_for(user:, organization:, event: nil)
    new(user: user, organization: organization, event: event).permissions
  end

  def self.permissions_for_events(user:, organization:, events:)
    at = Time.current
    event_ids = events.map(&:id)
    membership = organization.organization_memberships.find_by(user: user)
    assignments = organization.event_staff_assignments.where(user: user, event_id: event_ids).effective(at)
      .pluck(:event_id, :role).group_by(&:first)
    link_event_ids = organization.event_scanner_invite_redemptions.where(user: user, event_id: event_ids).effective(at)
      .distinct.pluck(:event_id).to_set
    events.to_h do |event|
      roles = assignments.fetch(event.id, []).map(&:last)
      [event.id, new(user: user, organization: organization, event: event, at: at,
        membership: membership, assignment_roles: roles, scanner_link_active: link_event_ids.include?(event.id)).permissions]
    end
  end

  def self.allowed?(**)
    new(**).allowed?
  end

  def self.manage_event_updates?(user:, organization:)
    organization.organization_memberships.effective.where(user: user, role: %i[owner manager]).exists?
  end

  def self.org_wide_event_viewer?(user:, organization:)
    return true if user.admin?

    membership = organization.organization_memberships.effective.find_by(user: user)
    return false unless membership

    !ASSIGNMENT_REQUIRED_ROLES.include?(membership.role)
  end

  def self.accessible_events(user:, organization:)
    return organization.events.all if user.admin?

    membership = organization.organization_memberships.find_by(user: user)
    return organization.events.none if membership&.status_revoked?

    link_ids = organization.event_scanner_invite_redemptions.effective.where(user: user).select(:event_id)
    eligible_link_events = if organization.status_active? &&
        organization.organizer_profile.present? &&
        !organization.organizer_profile.verification_status_suspended? &&
        (!OrganizerProfile.verification_gate_enabled? || organization.organizer_profile.verification_status_verified?)
      organization.events.with_door.where(id: link_ids).where.not(status: [:cancelled, :archived])
    else
      organization.events.none
    end

    if membership&.effective?
      return organization.events.all unless ASSIGNMENT_REQUIRED_ROLES.include?(membership.role)

      assigned_ids = organization.event_staff_assignments.effective.where(user: user).select(:event_id)
      return organization.events.where(id: assigned_ids).or(eligible_link_events)
    end

    eligible_link_events
  end

  def initialize(user:, organization:, permission: nil, event: nil, at: Time.current, membership: UNSET, assignment_roles: nil, scanner_link_active: nil)
    @user = user
    @organization = organization
    @permission = permission&.to_sym
    @event = event
    @at = at
    @membership = membership
    @assignment_roles = assignment_roles
    @scanner_link_active = scanner_link_active
  end

  def permissions
    PERMISSIONS.values.flatten.uniq.to_h { |permission| [permission, allowed?(permission)] }
  end

  def allowed?(permission = @permission)
    if event && DOOR_PERMISSIONS.include?(permission)
      @registration_without_door = event.registration_without_door? unless defined?(@registration_without_door)
      return false if @registration_without_door
    end
    return true if user.admin?
    return false unless event.nil? || event.organization_id == organization.id

    current_membership = resolved_membership
    return false if current_membership&.status_revoked?

    if current_membership&.effective?(at: at)
      membership_allowed = role_allowed?(current_membership.role, permission)
      if event && ASSIGNMENT_REQUIRED_ROLES.include?(current_membership.role)
        membership_allowed &&= assignment_allowed?(current_membership.role)
      end
      return true if membership_allowed || assignment_roles.any? { |role| role_allowed?(role, permission, assignment: true) }
    end

    return true if event && SCANNER_INVITE_PERMISSIONS.include?(permission) &&
      ScannerInvites::Manager.event_eligible_for_link?(event) && scanner_link_active?

    false
  end

  private

  attr_reader :user, :organization, :permission, :event, :at

  def resolved_membership
    return @membership unless @membership.equal?(UNSET)

    @membership = organization.organization_memberships.find_by(user: user)
  end

  def role_allowed?(role, permission, assignment: false)
    matrix = assignment ? EVENT_ASSIGNMENT_PERMISSIONS : PERMISSIONS
    matrix.fetch(role.to_sym, []).include?(permission)
  end

  def assignment_allowed?(role)
    assignment_roles.include?(role)
  end

  def assignment_roles
    return [] unless event

    @assignment_roles ||= event.event_staff_assignments.where(user_id: user.id).effective(at).pluck(:role)
  end

  def scanner_link_active?
    return false unless event
    return @scanner_link_active unless @scanner_link_active.nil?

    @scanner_link_active = event.event_scanner_invite_redemptions.where(user_id: user.id).effective(at).exists?
  end
end

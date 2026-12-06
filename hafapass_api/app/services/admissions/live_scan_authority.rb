# frozen_string_literal: true

module Admissions
  # Evaluates live door-scanning authority purely in memory from the actor's
  # locked membership, event assignment, and volunteer scanner invite rows.
  # Normal sync and online preview use this instead of HistoricalScanAuthority
  # (audit replay), so unrelated or organization-scoped audits (such as
  # ownership transfer) never interrupt live scanning and per-action work under
  # the door locks performs zero extra authorization SELECTs.
  class LiveScanAuthority
    def initialize(actor:, organization:, event:, memberships:, assignments:, redemptions:, tracking_started_at: nil)
      @actor = actor
      @organization = organization
      @event = event
      @memberships = Array(memberships)
      @assignments = Array(assignments)
      @redemptions = Array(redemptions)
      @tracking_started_at = tracking_started_at
    end

    def allowed_now?(permission = :scan, at: Time.current)
      return false if OrganizationAuthorization::DOOR_PERMISSIONS.include?(permission) && doorless?
      return true if @actor.admin?
      return false unless @event.organization_id == @organization.id

      membership = @memberships.first
      return false if membership&.status_revoked?

      if membership&.effective?(at: at)
        role = membership.role
        membership_allowed = role_allowed?(role, permission)
        active_roles = @assignments.select { |assignment| assignment.effective?(at: at) }.map(&:role)
        if OrganizationAuthorization::ASSIGNMENT_REQUIRED_ROLES.include?(role)
          membership_allowed &&= active_roles.include?(role)
        end
        return true if membership_allowed || active_roles.any? { |r| role_allowed?(r, permission, assignment: true) }
      end

      if OrganizationAuthorization::SCANNER_INVITE_PERMISSIONS.include?(permission) &&
          @redemptions.any? && ScannerInvites::Manager.event_eligible_for_link?(@event)
        return true if @redemptions.any? { |redemption| redemption.effective?(at: at) }
      end

      false
    end

    def allowed_scan_at?(at:, device:, now: Time.current, live: false)
      return false if doorless?

      # Deploy overlap and uninitialized tracking require journal recovery for
      # older recorded scans. The rollout floor is independent of current access.
      return false if !live && at < (@tracking_started_at || now)

      device_started_at = device.authorization_started_at || device.created_at
      return false if device_started_at.blank? || at < device_started_at
      return true if admin_effective_at?(at)
      return false unless @event.organization_id == @organization.id

      membership = @memberships.first
      return false if membership&.status_revoked?

      if membership&.effective?(at: now)
        if membership_direct_scan_effective_at?(membership, at, now: now)
          return true
        end

        if membership_active_at?(membership, at, now: now) &&
            @assignments.any? { |assignment| assignment_effective_at?(assignment, at, now: now) }
          return true
        end
      end

      return false unless @redemptions.any? && ScannerInvites::Manager.event_eligible_for_link?(@event)

      @redemptions.any? { |redemption| redemption_effective_at?(redemption, at, now: now) }
    end

    private

    def doorless?
      return @doorless if defined?(@doorless)

      @doorless = @event.registration_without_door?
    end

    def role_allowed?(role, permission, assignment: false)
      matrix = assignment ? OrganizationAuthorization::EVENT_ASSIGNMENT_PERMISSIONS : OrganizationAuthorization::PERMISSIONS
      matrix.fetch(role.to_sym, []).include?(permission)
    end

    def admin_effective_at?(at)
      return false unless @actor.admin?

      started_at = @actor.admin_since || @actor.updated_at || @actor.created_at
      started_at.present? && started_at <= at
    end

    def membership_direct_scan_effective_at?(membership, at, now:)
      return false unless membership.effective?(at: now)
      return false unless OrganizationMembership.direct_scan_role?(membership.role)

      started_at = membership.scan_access_started_at || membership.accepted_at || membership.created_at
      return false unless started_at.present? && started_at <= at

      membership.expires_at.nil? || membership.expires_at > at
    end

    def membership_active_at?(membership, at, now:)
      return false unless membership.effective?(at: now)

      started_at = membership.active_since || membership.accepted_at || membership.created_at
      return false unless started_at.present? && started_at <= at

      membership.expires_at.nil? || membership.expires_at > at
    end

    def assignment_effective_at?(assignment, at, now:)
      return false unless assignment.effective?(at: now)
      return false unless role_allowed?(assignment.role, :scan, assignment: true)

      started_at = assignment.scan_access_started_at || assignment.created_at
      return false unless started_at.present? && started_at <= at

      assignment.expires_at.nil? || assignment.expires_at > at
    end

    def redemption_effective_at?(redemption, at, now:)
      return false unless redemption.effective?(at: now)

      base_started_at = redemption.scan_access_started_at || redemption.joined_at || redemption.created_at
      return false if base_started_at.blank?

      started_at = [
        base_started_at,
        @organization.suspension_lifted_at,
        @event.organizer_profile&.suspension_lifted_at,
        @event.suspension_lifted_at
      ].compact.max

      return false if started_at > at
      return false unless redemption.joined_at.present? && redemption.joined_at <= at

      redemption.expires_at.present? && redemption.expires_at > at
    end
  end
end

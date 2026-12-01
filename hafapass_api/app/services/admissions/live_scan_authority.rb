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

    def allowed_scan_at?(at:, device:, now: Time.current)
      device_started_at = apply_tracking_cutoff(device.authorization_started_at || device.created_at, now: now)
      return false if device_started_at.blank? || at < device_started_at
      return true if admin_effective_at?(at, now: now)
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

    # Conservative rollout floor: any continuity timestamp coming from a
    # fallback, backfill, or pre-cutoff/overlap old-code write is clamped to at
    # least scan_access_tracking_started_at for live sync. When the setting is
    # nil (not initialized yet), treat the floor as `now` (fail closed ->
    # manager journal recovery) rather than applying no floor. Values written
    # by new code after the cutoff are unaffected.
    def apply_tracking_cutoff(started_at, now:)
      return nil if started_at.blank?

      floor = @tracking_started_at || now
      started_at < floor ? floor : started_at
    end

    def role_allowed?(role, permission, assignment: false)
      matrix = assignment ? OrganizationAuthorization::EVENT_ASSIGNMENT_PERMISSIONS : OrganizationAuthorization::PERMISSIONS
      matrix.fetch(role.to_sym, []).include?(permission)
    end

    def admin_effective_at?(at, now:)
      return false unless @actor.admin?

      started_at = apply_tracking_cutoff(@actor.admin_since || @actor.updated_at || @actor.created_at, now: now)
      started_at.present? && started_at <= at
    end

    def membership_direct_scan_effective_at?(membership, at, now:)
      return false unless membership.effective?(at: now)
      return false unless OrganizationMembership.direct_scan_role?(membership.role)

      started_at = apply_tracking_cutoff(membership.scan_access_started_at || membership.accepted_at || membership.created_at, now: now)
      return false unless started_at.present? && started_at <= at

      membership.expires_at.nil? || membership.expires_at > at
    end

    def membership_active_at?(membership, at, now:)
      return false unless membership.effective?(at: now)

      started_at = apply_tracking_cutoff(membership.active_since || membership.accepted_at || membership.created_at, now: now)
      return false unless started_at.present? && started_at <= at

      membership.expires_at.nil? || membership.expires_at > at
    end

    def assignment_effective_at?(assignment, at, now:)
      return false unless assignment.effective?(at: now)
      return false unless role_allowed?(assignment.role, :scan, assignment: true)

      started_at = apply_tracking_cutoff(assignment.scan_access_started_at || assignment.created_at, now: now)
      return false unless started_at.present? && started_at <= at

      assignment.expires_at.nil? || assignment.expires_at > at
    end

    def redemption_effective_at?(redemption, at, now:)
      return false unless redemption.effective?(at: now)

      base_started_at = redemption.scan_access_started_at || redemption.joined_at || redemption.created_at
      return false if base_started_at.blank?

      lifted_floor = [
        base_started_at,
        @organization.suspension_lifted_at,
        @event.organizer_profile&.suspension_lifted_at,
        @event.suspension_lifted_at
      ].compact.max

      started_at = apply_tracking_cutoff(lifted_floor, now: now)
      return false unless started_at.present? && started_at <= at
      return false unless redemption.joined_at.present? && redemption.joined_at <= at

      redemption.expires_at.present? && redemption.expires_at > at
    end
  end
end

# frozen_string_literal: true

module Admissions
  # Evaluates live door-scanning authority purely in memory from the actor's
  # locked membership, event assignment, and volunteer scanner invite rows.
  # Normal sync and online preview use this instead of HistoricalScanAuthority
  # (audit replay), so unrelated or organization-scoped audits (such as
  # ownership transfer) never interrupt live scanning and per-action work under
  # the door locks performs zero extra authorization SELECTs.
  class LiveScanAuthority
    def initialize(actor:, organization:, event:, memberships:, assignments:, redemptions:)
      @actor = actor
      @organization = organization
      @event = event
      @memberships = Array(memberships)
      @assignments = Array(assignments)
      @redemptions = Array(redemptions)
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

      if OrganizationAuthorization::SCANNER_INVITE_PERMISSIONS.include?(permission)
        return true if @redemptions.any? { |redemption| redemption.effective?(at: at) }
      end

      false
    end

    def allowed_scan_at?(at:, device:, now: Time.current)
      return false if device.authorization_started_at.present? && at < device.authorization_started_at
      return true if @actor.admin?
      return false unless @event.organization_id == @organization.id

      membership = @memberships.first
      return false if membership&.status_revoked?

      if membership && membership_effective_at?(membership, at, now: now)
        role = membership.role
        membership_allowed = role_allowed?(role, :scan)
        active_roles = @assignments.select { |assignment| assignment_effective_at?(assignment, at, now: now) }.map(&:role)
        if OrganizationAuthorization::ASSIGNMENT_REQUIRED_ROLES.include?(role)
          membership_allowed &&= active_roles.include?(role)
        end
        return true if membership_allowed || active_roles.any? { |r| role_allowed?(r, :scan, assignment: true) }
      end

      @redemptions.any? { |redemption| redemption_effective_at?(redemption, at, now: now) }
    end

    private

    def role_allowed?(role, permission, assignment: false)
      matrix = assignment ? OrganizationAuthorization::EVENT_ASSIGNMENT_PERMISSIONS : OrganizationAuthorization::PERMISSIONS
      matrix.fetch(role.to_sym, []).include?(permission)
    end

    def membership_effective_at?(membership, at, now:)
      return false unless membership.effective?(at: now)
      return false unless membership.scan_access_started_at.present? && membership.scan_access_started_at <= at

      membership.expires_at.nil? || membership.expires_at > at
    end

    def assignment_effective_at?(assignment, at, now:)
      return false unless assignment.effective?(at: now)
      return false unless assignment.scan_access_started_at.present? && assignment.scan_access_started_at <= at

      assignment.expires_at.nil? || assignment.expires_at > at
    end

    def redemption_effective_at?(redemption, at, now:)
      return false unless redemption.effective?(at: now)
      return false unless redemption.scan_access_started_at.present? && redemption.scan_access_started_at <= at
      return false unless redemption.joined_at.present? && redemption.joined_at <= at

      redemption.expires_at.present? && redemption.expires_at > at
    end
  end
end

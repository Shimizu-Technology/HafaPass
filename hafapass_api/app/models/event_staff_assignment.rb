# frozen_string_literal: true

class EventStaffAssignment < ApplicationRecord
  belongs_to :organization
  belongs_to :event
  belongs_to :user
  belongs_to :assigned_by_user, class_name: "User", optional: true

  enum :role, { box_office: 0, scanner: 1, manager: 2, scanner_lead: 3 }
  enum :status, { active: 0, revoked: 1 }, prefix: true

  validates :role, uniqueness: { scope: [:event_id, :user_id] }
  validate :event_matches_organization
  before_save :sync_scan_access_started_at
  after_create :audit_creation
  after_update :audit_changes

  scope :effective, ->(at = Time.current) { status_active.where("expires_at IS NULL OR expires_at > ?", at) }

  def self.grants_scan_role?(role_name)
    return false if role_name.blank?

    OrganizationAuthorization::EVENT_ASSIGNMENT_PERMISSIONS.fetch(role_name.to_sym, []).include?(:scan)
  end

  def effective?(at: Time.current)
    status_active? && (expires_at.nil? || expires_at > at)
  end

  private

  def sync_scan_access_started_at
    return if will_save_change_to_scan_access_started_at?

    now = Time.current
    unless effective?(at: now) && self.class.grants_scan_role?(role)
      self.scan_access_started_at = nil
      return
    end

    if new_record?
      self.scan_access_started_at = now
      return
    end

    was_grants_scan = status_in_database == "active" &&
      (expires_at_in_database.nil? || expires_at_in_database > now) &&
      self.class.grants_scan_role?(role_in_database)

    if !was_grants_scan
      self.scan_access_started_at = now
    elsif scan_access_started_at.nil?
      self.scan_access_started_at = created_at || now
    end
  end

  def audit_creation
    audit_assignment("event_staff.assigned", {})
  end

  def audit_changes
    changes = saved_changes.slice("role", "status", "expires_at")
    return if changes.empty?

    audit_assignment(status_revoked? ? "event_staff.revoked" : "event_staff.updated",
      changes.transform_values(&:first))
  end

  def audit_assignment(action, before)
    AuditLogger.record!(action: action, auditable: self, organization: organization, event: event,
      before_data: before.merge(target_user_id: user_id),
      after_data: { role: role, status: status, expires_at: expires_at, target_user_id: user_id,
        target_name: [user.first_name, user.last_name].compact.join(" ") })
  end

  def event_matches_organization
    return if event.nil? || organization.nil? || event.organization_id == organization_id

    errors.add(:event, "must belong to the same organization")
  end
end

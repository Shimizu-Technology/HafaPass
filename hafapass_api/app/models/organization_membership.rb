# frozen_string_literal: true

class OrganizationMembership < ApplicationRecord
  belongs_to :organization
  belongs_to :user, optional: true
  belongs_to :invited_by_user, class_name: "User", optional: true
  has_many :message_deliveries, dependent: :restrict_with_error

  enum :role, { owner: 0, manager: 1, finance: 2, marketer: 3, box_office: 4, scanner: 5 }
  enum :status, { invited: 0, active: 1, revoked: 2 }, prefix: true

  validates :user_id, uniqueness: { scope: :organization_id }, allow_nil: true
  validates :invited_email, format: { with: URI::MailTo::EMAIL_REGEXP }, allow_blank: true
  validate :active_membership_has_acceptance
  validate :user_or_invited_email_present
  validate :pending_event_assignments_shape
  before_save :sync_continuity_timestamps
  after_update :audit_acceptance

  scope :effective, ->(at = Time.current) { status_active.where("expires_at IS NULL OR expires_at > ?", at) }

  def self.direct_scan_role?(role_name)
    return false if role_name.blank?

    OrganizationAuthorization::PERMISSIONS.fetch(role_name.to_sym, []).include?(:scan) &&
      !OrganizationAuthorization::ASSIGNMENT_REQUIRED_ROLES.include?(role_name.to_s)
  end

  # expires_at is when an owner chose to end this person's access. It never
  # carries the invitation link's lifetime (see invitation_expires_at).
  def effective?(at: Time.current)
    status_active? && (expires_at.nil? || expires_at > at)
  end

  # pending / accepted / expired / revoked, for people reading a team list.
  def invitation_status(at: Time.current)
    return "revoked" if status_revoked?
    return effective?(at: at) ? "accepted" : "access_ended" if status_active?
    return "expired" if invitation_expires_at.nil? || invitation_expires_at <= at

    "pending"
  end

  def invitation_open?(at: Time.current)
    invitation_status(at: at) == "pending"
  end

  def pending_event_ids
    Array(pending_event_assignments).filter_map { |entry| entry["event_id"]&.to_i }
  end

  private

  def sync_continuity_timestamps
    now = Time.current
    currently_effective = effective?(at: now)
    was_effective = persisted? &&
      status_in_database == "active" &&
      (expires_at_in_database.nil? || expires_at_in_database > now)

    sync_active_since(now: now, currently_effective: currently_effective, was_effective: was_effective)
    sync_scan_access_started_at(now: now, currently_effective: currently_effective, was_effective: was_effective)
  end

  def sync_active_since(now:, currently_effective:, was_effective:)
    return if will_save_change_to_active_since?

    unless currently_effective
      self.active_since = nil
      return
    end

    if new_record?
      self.active_since = accepted_at || now
    elsif !was_effective
      self.active_since = now
    elsif active_since.nil?
      self.active_since = accepted_at || created_at || now
    end
  end

  def sync_scan_access_started_at(now:, currently_effective:, was_effective:)
    return if will_save_change_to_scan_access_started_at?

    unless currently_effective && self.class.direct_scan_role?(role)
      self.scan_access_started_at = nil
      return
    end

    if new_record?
      self.scan_access_started_at = accepted_at || now
      return
    end

    was_direct_scan = was_effective && self.class.direct_scan_role?(role_in_database)
    if !was_direct_scan
      self.scan_access_started_at = now
    elsif scan_access_started_at.nil?
      self.scan_access_started_at = accepted_at || created_at || now
    end
  end

  def audit_acceptance
    return unless saved_change_to_status? && status_active? && accepted_at

    AuditLogger.record!(action: "organization.invitation_accepted", auditable: self,
      actor: AuditContext.actor || user, organization: organization,
      before_data: saved_changes.slice("role", "status", "user_id", "accepted_at", "expires_at").transform_values(&:first),
      after_data: { target_user_id: user_id, target_name: [user&.first_name, user&.last_name].compact.join(" "),
        role: role, status: status, expires_at: expires_at, accepted_at: accepted_at })
  end

  def active_membership_has_acceptance
    if status_active? && (accepted_at.blank? || user_id.blank?)
      errors.add(:accepted_at, "and a user are required for an active membership")
    end
  end

  def pending_event_assignments_shape
    entries = pending_event_assignments
    valid = entries.is_a?(Array) && entries.all? do |entry|
      entry.is_a?(Hash) && entry["event_id"].present? && EventStaffAssignment.roles.key?(entry["role"].to_s)
    end
    errors.add(:pending_event_assignments, "are invalid") unless valid
  end

  def user_or_invited_email_present
    errors.add(:base, "A user or invited email is required") if user_id.blank? && invited_email.blank?
  end
end

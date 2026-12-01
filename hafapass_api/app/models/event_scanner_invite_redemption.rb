# frozen_string_literal: true

class EventScannerInviteRedemption < ApplicationRecord
  belongs_to :event_scanner_invite_link
  belongs_to :organization
  belongs_to :event
  belongs_to :user
  belongs_to :revoked_by_user, class_name: "User", optional: true

  enum :status, { active: 0, revoked: 1 }, prefix: true

  validates :joined_at, :expires_at, presence: true
  validates :user_id, uniqueness: { scope: :event_scanner_invite_link_id }
  validate :relationships_match_link
  before_save :sync_scan_access_started_at

  scope :effective, ->(at = Time.current) { status_active.where("joined_at <= ? AND expires_at > ?", at, at) }

  def effective?(at: Time.current)
    status_active? && joined_at.present? && joined_at <= at && expires_at.present? && expires_at > at && (revoked_at.nil? || revoked_at > at)
  end

  private

  def sync_scan_access_started_at
    return if will_save_change_to_scan_access_started_at?

    now = Time.current
    unless effective?(at: now)
      self.scan_access_started_at = nil
      return
    end

    if new_record?
      self.scan_access_started_at = joined_at || now
      return
    end

    was_effective = status_in_database == "active" &&
      joined_at_in_database.present? && joined_at_in_database <= now &&
      expires_at_in_database.present? && expires_at_in_database > now &&
      (revoked_at_in_database.nil? || revoked_at_in_database > now)

    if !was_effective
      self.scan_access_started_at = now
    elsif scan_access_started_at.nil?
      self.scan_access_started_at = joined_at || created_at || now
    end
  end

  def relationships_match_link
    return unless event_scanner_invite_link

    if organization_id != event_scanner_invite_link.organization_id
      errors.add(:organization, "must match the invite link")
    end
    if event_id != event_scanner_invite_link.event_id
      errors.add(:event, "must match the invite link")
    end
  end
end

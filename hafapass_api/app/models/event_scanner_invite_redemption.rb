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

  scope :effective, ->(at = Time.current) { status_active.where("joined_at <= ? AND expires_at > ?", at, at) }

  def effective?(at: Time.current)
    status_active? && joined_at.present? && joined_at <= at && expires_at.present? && expires_at > at && (revoked_at.nil? || revoked_at > at)
  end

  private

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

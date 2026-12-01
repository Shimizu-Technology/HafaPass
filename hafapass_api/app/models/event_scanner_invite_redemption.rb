# frozen_string_literal: true

class EventScannerInviteRedemption < ApplicationRecord
  belongs_to :event_scanner_invite_link
  belongs_to :organization
  belongs_to :event
  belongs_to :user
  belongs_to :event_staff_assignment

  validates :joined_at, presence: true
  validates :user_id, uniqueness: { scope: :event_scanner_invite_link_id }
  validate :relationships_match_link

  private

  def relationships_match_link
    return unless event_scanner_invite_link

    if organization_id != event_scanner_invite_link.organization_id
      errors.add(:organization, "must match the invite link")
    end
    if event_id != event_scanner_invite_link.event_id
      errors.add(:event, "must match the invite link")
    end
    if event_staff_assignment && (event_staff_assignment.event_id != event_id || event_staff_assignment.user_id != user_id)
      errors.add(:event_staff_assignment, "must match the event and volunteer")
    end
  end
end

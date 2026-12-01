# frozen_string_literal: true

class InventoryHold < ApplicationRecord
  # Released or expired holds return inventory to the public pages. The
  # 0-query guards run here; InventoryHoldReopenCheck decides after commit
  # whether the release reopened exhausted inventory and needs a cache bump.
  after_update :check_public_event_cache_reopen

  belongs_to :order
  belongs_to :order_item
  belongs_to :event
  belongs_to :ticket_type
  belongs_to :pricing_tier, optional: true

  enum :status, { active: 0, consumed: 1, released: 2, expired: 3 }

  validates :quantity, numericality: { only_integer: true, greater_than: 0 }
  validates :expires_at, presence: true
  validates :order_item_id, uniqueness: true

  scope :current, -> { active.where("inventory_holds.expires_at > ?", Time.current) }
  scope :due, -> { active.where(expires_at: ..Time.current) }

  def consume!(at: Time.current)
    update!(status: :consumed, consumed_at: at) if active?
  end

  def release!(reason:, at: Time.current, expired: false)
    return unless active?

    update!(
      status: expired ? :expired : :released,
      released_at: at,
      release_reason: reason
    )
  end

  private

  def check_public_event_cache_reopen
    return unless saved_change_to_status? && status_before_last_save == "active" && (released? || expired?)
    return unless PublicEventCache.enabled?
    return if PublicEventCache.bump_pending_for_current_transaction?

    # Holds stop counting against public inventory at expires_at (InventoryHold.current)
    # even before ExpireInventoryHoldsJob marks them expired. Once a hold is more than
    # PUBLIC_CACHE_TTL past expires_at, no live cached response could still count it.
    return if expired? && expires_at <= Time.current - Api::V1::EventsController::PUBLIC_CACHE_TTL

    InventoryHoldReopenCheck.register(self)
  end
end

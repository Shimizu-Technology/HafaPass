# frozen_string_literal: true

class InventoryHold < ApplicationRecord
  # Released or expired holds return inventory to the public pages. After the
  # release commits, InventoryHoldReopenRule bumps PublicEventCache when a live
  # cached response may still show that inventory as exhausted. Rails runs
  # after_commit only for records whose transaction, savepoints included,
  # actually committed; a hold created and released in one transaction never
  # counted publicly (on: :update skips it).
  after_update :note_public_inventory_freed
  after_commit :check_public_event_cache_reopen, on: :update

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

  # saved_changes describes only an instance's last save, so the transition
  # is noted here, right after the save that made it, and read after commit.
  # The note is not cleared on rollback: a rolled-back savepoint that saved
  # this hold again must not erase a release the parent still commits. A
  # stale note costs at most one extra check (a fully rolled-back release
  # restores status to active, which the commit guard rejects).
  def note_public_inventory_freed
    @public_inventory_freed = true if saved_change_to_status? && status_before_last_save == "active" && (released? || expired?)
  end

  # 0 queries until the guards pass; the rule itself never raises.
  def check_public_event_cache_reopen
    freed = @public_inventory_freed
    @public_inventory_freed = false
    return unless freed && (released? || expired?)
    return unless PublicEventCache.enabled?
    return unless InventoryHoldReopenRule.may_be_cached?(self)

    InventoryHoldReopenRule.call(self)
  end
end

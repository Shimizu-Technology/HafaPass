# frozen_string_literal: true

class InventoryHold < ApplicationRecord
  include PublicEventCacheBuster

  # Public pages stop counting a hold at expires_at (InventoryHold.current), and
  # a cached public response is at most PUBLIC_CACHE_TTL old. So once expires_at
  # is further back than that (plus a little clock slack), every live cached
  # response was built after the hold stopped counting and none can still show
  # its inventory as taken: releasing or expiring it changes nothing public.
  # This is what keeps the cache warm while ExpireInventoryHoldsJob clears
  # abandoned checkouts. Any other release (a buyer cancelling, an early
  # expiry) bumps exactly as before.
  PUBLIC_RELEASE_LOOKBACK = Api::V1::EventsController::PUBLIC_CACHE_TTL + 2.seconds

  # Released or expired holds return inventory to the public pages.
  busts_public_event_cache on: :update, condition: lambda {
    saved_change_to_status? && (released? || expired?) && !stopped_counting_before_public_cache?
  }

  belongs_to :order
  belongs_to :order_item
  belongs_to :event
  belongs_to :ticket_type
  belongs_to :pricing_tier, optional: true

  has_many :inventory_allocation_draws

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

  def stopped_counting_before_public_cache?
    expires_at <= PUBLIC_RELEASE_LOOKBACK.ago
  end
end

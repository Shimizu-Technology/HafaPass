# frozen_string_literal: true

class InventoryHold < ApplicationRecord
  # Released or expired holds return inventory to the public pages, but only
  # bump the shared cache when this transition can reopen exhausted inventory
  # for a still-fresh cache entry. Cheap 0-query guards run in after_update;
  # the inventory queries run in after_commit (outside the checkout/cancel/
  # expiry event row lock) against committed state. A spurious bump is
  # harmless and a missed reopen is bounded by PUBLIC_CACHE_TTL (15 s).
  after_update :schedule_public_event_cache_check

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

  class << self
    def reopened_exhausted_inventory?(event_id:, ticket_type_id:, pricing_tier_id:, quantity:, event: nil, at: Time.current)
      quantity_available, quantity_sold, is_pass =
        TicketType.where(id: ticket_type_id).pick(:quantity_available, :quantity_sold, :is_pass)
      return false if quantity_available.nil?

      return true if ticket_type_reopened?(
        event_id: event_id,
        ticket_type_id: ticket_type_id,
        quantity_available: quantity_available,
        quantity_sold: quantity_sold,
        quantity: quantity,
        at: at
      )
      return true if pricing_tier_id.present? && pricing_tier_reopened?(pricing_tier_id, quantity, at)

      ev = event || Event.find_by(id: event_id)
      return true if ev&.max_capacity.present? && EventCapacity.remaining_for(ev, at: at).between?(1, quantity)
      return true if is_pass && pass_included_event_reopened?(ticket_type_id, quantity, at)

      false
    end

    private

    def ticket_type_reopened?(event_id:, ticket_type_id:, quantity_available:, quantity_sold:, quantity:, at:)
      return false if quantity_available <= quantity_sold

      held = InventoryHold.active.where(ticket_type_id: ticket_type_id).where("expires_at > ?", at).sum(:quantity)
      waitlist = WaitlistOffer.holding_inventory(at).where(ticket_type_id: ticket_type_id).sum(:quantity)
      seat_held = if EventSeatingConfiguration.where(event_id: event_id).exists?
        SeatHold.status_active.joins(:seat_hold_session, :event_seat)
          .where(event_seats: { ticket_type_id: ticket_type_id })
          .where(seat_hold_sessions: { status: SeatHoldSession.statuses[:active] })
          .where("seat_hold_sessions.expires_at > ?", at).count
      else
        0
      end
      remaining = [quantity_available - quantity_sold - held - waitlist - seat_held, 0].max
      remaining.between?(1, quantity)
    end

    def pricing_tier_reopened?(pricing_tier_id, quantity, at)
      tier = PricingTier.find_by(id: pricing_tier_id)
      return false unless tier&.quantity_based?

      tier.remaining_quantity(at: at).between?(1, quantity)
    end

    def pass_included_event_reopened?(ticket_type_id, quantity, at)
      included = Event.joins(:pass_inclusions)
        .where(ticket_type_included_events: { ticket_type_id: ticket_type_id })
        .where.not(status: Event::INELIGIBLE_PASS_NIGHT_STATUSES)
        .where.not(max_capacity: nil)
        .to_a
      return false if included.blank?

      EventCapacity.remaining_for_events(included, at: at).values.any? { |remaining| remaining.between?(1, quantity) }
    end
  end

  private

  def schedule_public_event_cache_check
    return unless saved_change_to_status? && status_before_last_save == "active" && (released? || expired?)
    return unless PublicEventCache.enabled?
    return if PublicEventCache.bump_pending_for_current_transaction?

    # Holds stop counting against public inventory at expires_at (InventoryHold.current)
    # even before ExpireInventoryHoldsJob marks them expired. Once a hold is more than
    # PUBLIC_CACHE_TTL past expires_at, no live cached response could still count it.
    return if expired? && expires_at <= Time.current - Api::V1::EventsController::PUBLIC_CACHE_TTL

    hold_event_id = event_id
    hold_ticket_type_id = ticket_type_id
    hold_pricing_tier_id = pricing_tier_id
    hold_quantity = quantity
    hold_event = association(:event).loaded? ? event : nil

    PublicEventCache.bump_after_commit_if! do
      self.class.reopened_exhausted_inventory?(
        event_id: hold_event_id,
        ticket_type_id: hold_ticket_type_id,
        pricing_tier_id: hold_pricing_tier_id,
        quantity: hold_quantity,
        event: hold_event,
        at: Time.current
      )
    end
  end
end

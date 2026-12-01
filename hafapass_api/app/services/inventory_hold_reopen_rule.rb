# frozen_string_literal: true

# Decides, after a hold release commits, whether a live public cache entry may
# still show inventory as exhausted that the release brought back, and bumps
# PublicEventCache if so.
#
# InventoryHold runs this from after_commit (never under the checkout, cancel
# or expiry locks) for each hold that went active -> released/expired. For
# every scope the hold counts against (its ticket type, quantity price tier,
# event max_capacity and, for a pass, each included night's max_capacity) it
# reads committed state and bumps when
#
#   1 <= remaining_now <= recently_freed(scope)
#
# recently_freed is the quantity of holds in the scope that stopped counting
# publicly within LOOKBACK: released or expired in the window, or reaching
# expires_at in the window (public counts drop a hold at expires_at).
#
# Why it never misses a reopen a live entry could hide: a cached response is
# built from data read after its `at`, and lives until at most
# at + PUBLIC_CACHE_TTL, so every live entry read inventory at some t within
# the window. If it shows the scope exhausted, remaining(t) = 0. Other ways
# inventory comes back (tickets cancelled or refunded, waitlist offers ending,
# organizer edits) bump unconditionally and kill that entry. Otherwise
#
#   remaining_now = 0 + holds_freed(t..now) - acquired(t..now) <= recently_freed
#
# so the rule fires. It can over-bump, which only costs a cache refill; with
# thousands of tickets left it essentially never fires. Concurrent releases
# need no attribution: each runs its check after its own commit, so the check
# that runs after the last commit sees all of them. (Seat-hold releases are
# outside this rule and, as before, wait for the TTL.)
#
# The check never raises: it runs beside other after-commit work (provider
# payment cleanup) that must still run.
class InventoryHoldReopenRule
  # PUBLIC_CACHE_TTL plus slack for clock differences between processes.
  LOOKBACK = Api::V1::EventsController::PUBLIC_CACHE_TTL + 2.seconds

  Scope = Struct.new(:remaining, :ticket_type_ids, :event_id, :pricing_tier_id) do
    def covers?(row)
      ticket_type_ids.include?(row.ticket_type_id) ||
        (!event_id.nil? && row.event_id == event_id) ||
        (!pricing_tier_id.nil? && row.pricing_tier_id == pricing_tier_id)
    end
  end
  FreedRow = Struct.new(:event_id, :ticket_type_id, :pricing_tier_id, :quantity)

  # 0 queries. A hold that stopped counting publicly (at expires_at) more than
  # LOOKBACK ago is not counted by any live cached response.
  def self.may_be_cached?(hold, at: Time.current)
    hold.expires_at > at - LOOKBACK
  end

  def self.call(hold)
    new(hold).call
  end

  def initialize(hold)
    @hold = hold
  end

  def call
    PublicEventCache.bump! if reopened?
  rescue StandardError => e
    Rails.logger.warn({ event: "public_event_cache_reopen_check_failed", error_class: e.class.name }.to_json)
  end

  def reopened?
    scopes = scopes_with_inventory_left
    return false if scopes.empty?

    # Read after the remaining counts, so the window covers every release
    # those counts include.
    freed = recently_freed(scopes)
    scopes.any? { |scope| scope.remaining <= freed.sum { |row| scope.covers?(row) ? row.quantity : 0 } }
  end

  private

  attr_reader :hold

  def scopes_with_inventory_left
    at = Time.current
    ticket_type = TicketType.find_by(id: hold.ticket_type_id)
    return [] unless ticket_type

    scopes = []
    scopes << Scope.new(ticket_type.available_quantity, [ticket_type.id]) unless ticket_type.quantity_available.nil?

    tier = hold.pricing_tier_id && PricingTier.find_by(id: hold.pricing_tier_id)
    scopes << Scope.new(tier.remaining_quantity(at: at), [], nil, tier.id) if tier&.quantity_based?

    scopes.concat(event_capacity_scopes(ticket_type, at))
    scopes.select { |scope| scope.remaining >= 1 }
  end

  # The hold's own event and, for a pass, every included night: pass holds
  # count against each night's max_capacity (EventCapacity), so holds of any
  # pass including a night are freed into that night too.
  def event_capacity_scopes(ticket_type, at)
    event_ids = [hold.event_id]
    event_ids.concat(TicketTypeIncludedEvent.where(ticket_type_id: ticket_type.id).pluck(:included_event_id)) if ticket_type.is_pass?
    events = Event.where(id: event_ids.uniq).where.not(max_capacity: nil).to_a
    return [] if events.empty?

    remaining = EventCapacity.remaining_for_events(events, at: at)
    passes = TicketTypeIncludedEvent.where(included_event_id: events.map(&:id))
      .pluck(:included_event_id, :ticket_type_id).group_by(&:first)
    events.map do |event|
      Scope.new(remaining.fetch(event.id), passes.fetch(event.id, []).map(&:last), event.id)
    end
  end

  def recently_freed(scopes)
    at = Time.current
    cutoff = at - LOOKBACK
    in_scope = InventoryHold.where(ticket_type_id: scopes.flat_map(&:ticket_type_ids).uniq)
      .or(InventoryHold.where(event_id: scopes.filter_map(&:event_id)))
      .or(InventoryHold.where(pricing_tier_id: scopes.filter_map(&:pricing_tier_id)))

    # Listing every status lets PostgreSQL range-scan
    # index_inventory_holds_on_status_and_expires_at for expires_at > cutoff:
    # holds created in roughly the last hold duration, never the table's
    # history. A hold whose expires_at is before the cutoff stopped counting
    # before the window, whenever it was released.
    in_scope
      .where(status: InventoryHold.statuses.values)
      .where("inventory_holds.expires_at > ?", cutoff)
      .where(
        "inventory_holds.expires_at <= :at OR (inventory_holds.status IN (:freed) AND inventory_holds.released_at > :cutoff)",
        at: at, cutoff: cutoff, freed: InventoryHold.statuses.values_at("released", "expired")
      )
      .pluck(:event_id, :ticket_type_id, :pricing_tier_id, :quantity)
      .map { |row| FreedRow.new(*row) }
  end
end

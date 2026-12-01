# frozen_string_literal: true

# Decides, after an order's hold releases commit, whether they reopened
# exhausted public inventory and so need a PublicEventCache bump.
#
# InventoryHold registers each active -> released/expired transition here once
# its 0-query guards pass. Every hold one order releases in a transaction joins
# one check, which runs once after the transaction commits (never under the
# checkout/cancel/expiry locks) and reads committed state. For each scope the
# order released into (ticket type, quantity price tier, event max_capacity,
# included pass night) it compares the remaining inventory with the order's
# total released quantity there: 1 <= remaining <= released means the scope
# was exhausted before the release, so cached pages may show it sold out.
#
# A spurious bump is harmless; a missed one leaves a public page stale for at
# most Api::V1::EventsController::PUBLIC_CACHE_TTL. A rollback drops the check,
# and the check never raises: it runs after commit, beside other callbacks
# (provider payment cleanup) that must still run.
class InventoryHoldReopenCheck
  # [transaction, { order_id => check }] for the most recent transaction that
  # registered a check on this thread. It only deduplicates registrations: the
  # commit callback holds its own checks, so overwriting or clearing this
  # pointer can at worst run an extra check, never skip one.
  CURRENT_KEY = :hafapass_inventory_hold_reopen_checks

  Release = Struct.new(:event_id, :ticket_type_id, :pricing_tier_id, :quantity)

  class << self
    def register(hold)
      transaction = ApplicationRecord.with_connection(&:current_transaction)
      return new.add(hold).run unless transaction.open?

      (checks_for(transaction)[hold.order_id] ||= new).add(hold)
    end

    private

    def checks_for(transaction)
      state = ActiveSupport::IsolatedExecutionState
      current = state[CURRENT_KEY]
      return current.last if current&.first.equal?(transaction)

      checks = {}
      state[CURRENT_KEY] = [transaction, checks]
      forget = -> { state[CURRENT_KEY] = nil if state[CURRENT_KEY]&.first.equal?(transaction) }
      transaction.after_rollback(&forget)
      transaction.after_commit do
        forget.call
        # A bump already queued for this transaction covers the release.
        checks.each_value(&:run) unless PublicEventCache.bump_queued_for?(transaction)
      end
      checks
    end
  end

  def initialize
    @releases = []
  end

  def add(hold)
    @releases << Release.new(hold.event_id, hold.ticket_type_id, hold.pricing_tier_id, hold.quantity)
    self
  end

  def run(at: Time.current)
    PublicEventCache.bump! if PublicEventCache.enabled? && reopens?(at)
  rescue StandardError => e
    Rails.logger.warn({ event: "public_event_cache_reopen_check_failed", error_class: e.class.name }.to_json)
  end

  def reopens?(at)
    ticket_type_reopened?(at) || pricing_tier_reopened?(at) || event_capacity_reopened?(at)
  end

  private

  def reopened?(remaining, released)
    remaining >= 1 && remaining <= released
  end

  def released_by(attribute)
    @releases.each_with_object(Hash.new(0)) do |release, totals|
      key = release.public_send(attribute)
      totals[key] += release.quantity if key
    end
  end

  # [id, event_id, quantity_available, quantity_sold, is_pass] per released ticket type.
  def ticket_type_rows
    @ticket_type_rows ||= TicketType.where(id: released_by(:ticket_type_id).keys)
      .pluck(:id, :event_id, :quantity_available, :quantity_sold, :is_pass)
  end

  def ticket_type_reopened?(at)
    released = released_by(:ticket_type_id)
    limited = ticket_type_rows.reject { |row| row[2].nil? }
    return false if limited.empty?

    ids = limited.map(&:first)
    held = InventoryHold.active.where(ticket_type_id: ids).where("expires_at > ?", at)
      .group(:ticket_type_id).sum(:quantity)
    waitlist = WaitlistOffer.holding_inventory(at).where(ticket_type_id: ids).group(:ticket_type_id).sum(:quantity)
    seated = seat_holds_by_ticket_type(limited, at)

    limited.any? do |id, _event_id, available, sold, _is_pass|
      remaining = available - sold - held.fetch(id, 0) - waitlist.fetch(id, 0) - seated.fetch(id, 0)
      reopened?(remaining, released[id])
    end
  end

  def seat_holds_by_ticket_type(rows, at)
    seated_event_ids = EventSeatingConfiguration.where(event_id: rows.map(&:second).uniq).pluck(:event_id)
    return {} if seated_event_ids.empty?

    ids = rows.select { |row| seated_event_ids.include?(row[1]) }.map(&:first)
    SeatHold.status_active.joins(:seat_hold_session, :event_seat)
      .where(event_seats: { ticket_type_id: ids })
      .where(seat_hold_sessions: { status: SeatHoldSession.statuses[:active] })
      .where("seat_hold_sessions.expires_at > ?", at)
      .group("event_seats.ticket_type_id").count
  end

  def pricing_tier_reopened?(at)
    released = released_by(:pricing_tier_id)
    return false if released.empty?

    PricingTier.where(id: released.keys, tier_type: :quantity_based).any? do |tier|
      reopened?(tier.remaining_quantity(at: at), released[tier.id])
    end
  end

  # A hold counts against its own event's max_capacity and, for a pass, against
  # every eligible included night's max_capacity.
  def event_capacity_reopened?(at)
    direct = released_by(:event_id)
    by_ticket_type = released_by(:ticket_type_id)
    pass_ids = ticket_type_rows.select(&:last).map(&:first)
    nights = Hash.new(0)
    TicketTypeIncludedEvent.where(ticket_type_id: pass_ids).pluck(:ticket_type_id, :included_event_id)
      .each { |ticket_type_id, night_id| nights[night_id] += by_ticket_type[ticket_type_id] }

    events = Event.where(id: (direct.keys | nights.keys)).where.not(max_capacity: nil).to_a
    return false if events.empty?

    ineligible = Event::INELIGIBLE_PASS_NIGHT_STATUSES.map(&:to_s)
    remaining = EventCapacity.remaining_for_events(events, at: at)
    events.any? do |event|
      released = direct[event.id] + (ineligible.include?(event.status) ? 0 : nights[event.id])
      reopened?(remaining.fetch(event.id), released)
    end
  end
end

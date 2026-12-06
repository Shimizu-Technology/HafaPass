class TicketType < ApplicationRecord
  include OperationalAuditable
  include PublicEventCacheBuster

  # Organizer saves only: checkout and refunds move quantity_sold with
  # increment!/decrement!, which run no callbacks.
  busts_public_event_cache

  audits_operations :ticket_type,
    fields: %w[event_id kind price_cents quantity_available max_per_order max_per_buyer door_allocation sort_order sales_start_at sales_end_at
      attendee_info_mode door_check_mode scanner_show_buyer visibility admissions_per_night pass_transfer_cap],
    observe: %w[name description door_alert_label door_instructions]

  include Translatable

  translates :name, :description, context: "Ticket option for an event sold on HåfaPass, a ticketing site in Guam. " \
    "Keep names of people, performers, venues, sponsors and brands as written."

  belongs_to :event
  has_many :tickets, dependent: :restrict_with_error
  has_many :order_items, dependent: :restrict_with_error
  has_many :inventory_holds, dependent: :restrict_with_error
  has_many :waitlist_offers, dependent: :restrict_with_error
  has_many :event_seats, dependent: :restrict_with_error
  has_many :seat_holds, through: :event_seats
  # Destroy pass links before inventory allocations so link removal still reads
  # settled allocations when preserving an included night's earliest stock stamp.
  has_many :ticket_type_included_events, -> { order(:position, :id) }, dependent: :destroy
  has_many :included_events, through: :ticket_type_included_events
  before_destroy :lock_settled_inventory_allocations, prepend: true
  has_many :inventory_allocations, dependent: :destroy
  has_many :pricing_tiers, -> { order(:position, :id) }, dependent: :destroy
  # Deleting a type a code names would widen a scoped code to every type, so
  # the organizer removes it from those codes first (kept_by_codes).
  has_many :promo_code_ticket_types

  # A blank per-order limit means this many for public online checkout; staff
  # sales (box office, guest list) treat blank as unlimited. See OrderCreator.
  DEFAULT_MAX_PER_ORDER = 10
  # Whether checkout asks for each ticket's attendee: "none" keeps the buyer's
  # name on every ticket.
  ATTENDEE_INFO_MODES = %w[none name_only name_and_email].freeze
  DOOR_CHECK_MODES = %w[instant verify].freeze
  # "public" is listed and sold to everyone. "hidden" is sold online only to a
  # buyer with an access code that unlocks it (staff sales still see it).
  # "off" is not sold anywhere until it is switched back on.
  VISIBILITIES = %w[public hidden off].freeze
  MINIMUM_CARD_TOTAL_MESSAGE = "Ticket price must leave the buyer paying at least $0.50 per ticket including fees " \
    "(the smallest card payment). Set it to $0.00 for a free ticket, raise the price, or have buyers pay the fees."

  validates :name, presence: true
  validates :price_cents, presence: true, numericality: { greater_than_or_equal_to: 0 }
  validates :quantity_available, presence: true, numericality: { greater_than: 0 }
  validates :offline_overflow_quantity, numericality: { only_integer: true, greater_than_or_equal_to: 0 }
  validates :quantity_sold, numericality: { only_integer: true, greater_than_or_equal_to: 0 }
  validates :max_per_order, numericality: { only_integer: true, greater_than: 0 }, allow_nil: true
  validates :max_per_buyer, numericality: { only_integer: true, greater_than: 0 }, allow_nil: true
  validates :door_allocation, numericality: { only_integer: true, greater_than_or_equal_to: 0 }, allow_nil: true
  validates :admissions_per_night, numericality: { only_integer: true, in: 1..10 }
  validates :pass_transfer_cap, numericality: { only_integer: true, in: 0..2_147_483_647 }

  validates :attendee_info_mode, inclusion: { in: ATTENDEE_INFO_MODES }
  validates :door_check_mode, inclusion: { in: DOOR_CHECK_MODES }
  validates :visibility, inclusion: { in: VISIBILITIES }

  KINDS = %w[admission registration].freeze
  INVENTORY_SETUP_FIELDS = %w[event_id kind is_pass admissions_per_night quantity_available quantity_sold
    door_allocation offline_overflow_quantity].freeze
  validates :kind, inclusion: { in: KINDS }
  validate { RegistrationClassification.new(self).validate_type }
  after_save :assign_registration_external_id, if: -> { registration_kind? && saved_change_to_kind? }

  scope :legacy_checkout, -> { where(kind: "admission") }
  scope :publicly_listed, -> { legacy_checkout.where(visibility: "public") }
  validates :door_alert_label, length: { maximum: 120 }, allow_nil: true
  validates :door_instructions, length: { maximum: 400 }, allow_nil: true
  validates :scanner_show_buyer, inclusion: { in: [true, false] }
  normalizes :door_alert_label, :door_instructions, with: ->(value) { value.strip.presence }
  validate :chronological_sales_window
  validate :sales_window_contains_pricing_tiers, if: -> { persisted? && (will_save_change_to_sales_start_at? || will_save_change_to_sales_end_at?) }
  validate :buyer_total_meets_card_minimum, if: -> { will_save_change_to_price_cents? }
  # Prepended callbacks run last-declared first: lock event(s) -> type first,
  # then verify promo code links and settled allocations before dependent destroys.
  before_destroy :kept_by_codes, prepend: true
  before_destroy :lock_destroy_context, prepend: true
  after_destroy :preserve_seller_stock_history

  delegate :machine_translation_eligible?, to: :event

  # Name and description in a buyer's language, falling back to English.
  def content_for(locale)
    code = AppLocale.normalize(locale)
    code = AppLocale::DEFAULT unless code && AppLocale.enabled?(code)
    name_text, name_machine = translated_value(:name, code)
    description_text, description_machine = translated_value(:description, code)
    { name: name_text, description: description_text, machine_translated: name_machine || description_machine }
  end

  def pass?
    is_pass?
  end

  def admissions_for_pass
    pass? ? admissions_per_night : 1
  end

  def validate_inventory_setup(validation_errors)
    sold_quantity_within_capacity(validation_errors)
    door_allocation_within_capacity(validation_errors)
    admissions_per_night_unchanged_with_commitments(validation_errors)
  end

  def admissions_per_night_unchanged_with_commitments(validation_errors)
    return unless persisted? && will_save_change_to_admissions_per_night?
    # A released checkout can still receive a late capture and issue tickets
    # from its original order items.
    return unless quantity_sold.to_i.positive? || tickets.exists? || order_items.exists? ||
      waitlist_offers.holding_inventory.exists? || inventory_allocations.exists?

    validation_errors.add(:admissions_per_night, :pass_inventory_committed)
  end
  private :admissions_per_night_unchanged_with_commitments

  def collects_attendee_name?
    attendee_info_mode != "none"
  end

  def collects_attendee_email?
    attendee_info_mode == "name_and_email"
  end

  def sold_out?
    available_quantity.zero?
  end

  def available_quantity(at: Time.current, allocated_quantity: nil)
    return checkout_available_quantity(at: at) if allocated_quantity.nil?

    reserved = allocated_quantity + active_holds_quantity(at: at) + active_waitlist_offer_quantity(at: at) +
      active_seat_holds_quantity(at: at)
    [sale_inventory_after_issued - reserved, 0].max
  end

  # Checkout holds the event and ticket type locks when deciding what to sell.
  def checkout_available_quantity(at:)
    [uncommitted_sale_quantity(at: at), 0].max
  end

  def sale_inventory_after_issued
    # quantity_sold already counts the offline overflow. Start from the
    # configured limit, not the larger validity bound used to record it.
    quantity_available - quantity_sold
  end

  def uncommitted_sale_quantity(at:)
    sale_inventory_after_issued - reserved_quantity(at: at)
  end

  # Count all reservations at the same instant. An expired checkout can
  # return its draw to a named hold without changing the total commitment.
  def reserved_quantity(at:)
    inventory = inventory_holds.active.where("inventory_holds.expires_at > ?", at)
    offers = waitlist_offers.holding_inventory(at)
    seats = active_seat_holds(at: at)
    allocations = inventory_allocations.select("COALESCE(SUM(#{InventoryAllocation.committed_sql(at)}), 0)")
    self.class.connection.select_value(<<~SQL, "Ticket type reservations").to_i
      SELECT COALESCE((#{inventory.select("SUM(inventory_holds.quantity)").to_sql}), 0)
           + COALESCE((#{offers.select("SUM(waitlist_offers.quantity)").to_sql}), 0)
           + (#{seats.select("COUNT(*)").to_sql})
           + (#{allocations.to_sql})
    SQL
  end

  private :reserved_quantity

  def active_holds_quantity(at: Time.current)
    if inventory_holds.loaded?
      return inventory_holds.sum { |hold| hold.active? && hold.expires_at > at ? hold.quantity : 0 }
    end

    inventory_holds.active.where("inventory_holds.expires_at > ?", at).sum(:quantity)
  end

  def active_waitlist_offer_quantity(at: Time.current)
    if waitlist_offers.loaded?
      return waitlist_offers.sum { |offer| offer.offered? && offer.expires_at > at ? offer.quantity : 0 }
    end

    waitlist_offers.holding_inventory(at).sum(:quantity)
  end

  def active_seat_holds_quantity(at: Time.current)
    if event_seats.loaded? && event_seats.all? { |seat| seat.active_precheckout_seat_holds.loaded? }
      return event_seats.sum do |event_seat|
        event_seat.active_precheckout_seat_holds.length
      end
    end

    active_seat_holds(at: at).count
  end

  def door_sold_quantity
    if tickets.loaded? && tickets.all? { |ticket| ticket.association(:order).loaded? }
      return tickets.count { |ticket| ticket.parent_ticket_id.nil? && !ticket.cancelled? && ticket.order.source == "box_office" }
    end

    tickets.where(parent_ticket_id: nil).joins(:order).where(orders: { source: "box_office" }).where.not(status: :cancelled).count
  end

  def door_held_quantity
    if inventory_holds.loaded? && inventory_holds.all? { |hold| hold.association(:order).loaded? }
      return inventory_holds.sum { |hold| hold.active? && hold.expires_at > Time.current &&
        hold.order.source == "box_office" ? hold.quantity : 0 }
    end

    inventory_holds.current.joins(:order).where(orders: { source: "box_office" }).sum(:quantity)
  end

  def door_available_quantity(reserved_seat_quantity: 0, public_quantity: available_quantity)
    available = public_quantity + reserved_seat_quantity
    door_allocation.nil? ? available : [available, door_cap_remaining].min
  end

  def door_cap_remaining
    [door_allocation - door_sold_quantity - door_held_quantity - inventory_allocations.sum(:offline_reserved_quantity), 0].max
  end

  def registration_kind?
    kind == "registration"
  end

  def publicly_listed?
    !registration_kind? && visibility == "public"
  end

  def hidden?
    visibility == "hidden"
  end

  def switched_off?
    visibility == "off"
  end

  # A paused ticket type (Passes::NightRefunds pauses a pass when one of its
  # nights is cancelled) is off sale until the organizer resumes it, even
  # when an access code unlocks it.
  def on_sale?(at: Time.current)
    !registration_kind? && !switched_off? && sales_paused_at.nil? &&
      (sales_start_at.nil? || sales_start_at <= at) &&
      (sales_end_at.nil? || sales_end_at > at)
  end

  def sales_paused?
    sales_paused_at.present?
  end

  # Evaluates pricing tiers in order and returns the current effective price.
  def current_price_cents(at: Time.current)
    active_pricing_tier(at: at)&.price_cents || price_cents
  end

  def active_pricing_tier(at: Time.current)
    pricing_tiers.find { |tier| tier.active?(at: at) }
  end

  def next_pricing_tier(at: Time.current)
    tiers = pricing_tiers.to_a
    active_index = tiers.index { |tier| tier.active?(at: at) }
    return tiers[active_index + 1] if active_index

    tiers.select { |tier| tier.time_based? && tier.starts_at && tier.starts_at > at }.min_by(&:starts_at)
  end

  def with_inventory_lock(&block)
    with_lock(&block)
  end

  private

  def lock_destroy_context
    persisted_event_id = event_id_in_database || event_id
    included_ids = TicketTypeIncludedEvent.where(ticket_type_id: id).pluck(:included_event_id)
    events = Event.where(id: [persisted_event_id, *included_ids].compact.uniq).order(:id).lock("FOR NO KEY UPDATE").index_by(&:id)
    locked_type = TicketType.lock.find_by(id: id)
    unless locked_type && locked_type.event_id == persisted_event_id
      errors.add(:event, "changed. Refresh and try again.")
      throw :abort
    end

    current_included_ids = TicketTypeIncludedEvent.where(ticket_type_id: id).pluck(:included_event_id)
    if (current_included_ids - events.keys).any?
      errors.add(:base, "Included events changed. Refresh and try again.")
      throw :abort
    end

    seller = events[persisted_event_id]
    if seller && seller.first_stock_reserved_at.nil? && !destroyed_by_association
      type_history = RegistrationStockHistory.historical_reservation_at(locked_type)
      if type_history
        @pre_destroy_seller_id = seller.id
        @pre_destroy_seller_history_at = [RegistrationStockHistory.historical_reservation_at(seller), type_history].compact.min
      end
    end
  end

  def preserve_seller_stock_history
    return unless @pre_destroy_seller_id && @pre_destroy_seller_history_at && !destroyed_by_association

    seller = Event.find_by(id: @pre_destroy_seller_id)
    RegistrationStockHistory.stamp!(events: [seller], at: @pre_destroy_seller_history_at) if seller
  end

  def kept_by_codes
    codes = PromoCode.joins(:promo_code_ticket_types).where(promo_code_ticket_types: { ticket_type_id: id })
      .order(:code).pluck(:code)
    return if codes.empty?

    listed = codes.first(5).join(", ") + (codes.length > 5 ? " and #{codes.length - 5} more" : "")
    errors.add(:base, :named_by_codes,
      message: "Remove this ticket type from #{"code".pluralize(codes.length)} #{listed} before deleting it")
    throw :abort
  end

  def lock_settled_inventory_allocations
    # A void releases inventory, but the original device can still send sales.
    voided_packs = OfflineCashPack.where(event_id: event_id).where.not(voided_at: nil)
    if voided_packs.where(<<~SQL.squish, id.to_s).exists?
      EXISTS (SELECT 1 FROM jsonb_array_elements(lines) AS line
        WHERE line->>'ticket_type_id' = ? AND (line->>'remaining')::integer > 0)
    SQL
      errors.add(:base, :outstanding_offline_sales,
        message: "This ticket type still has a voided offline pack that may contain unsynced sales.")
      throw :abort
    end

    if inventory_allocations.unsettled.exists?
      errors.add(:base, "Release active holds before deleting this ticket type.")
      throw :abort
    end

    inventory_allocations.order(:id).lock.load
  end

  def active_seat_holds(at:)
    seat_holds.status_active.joins(:seat_hold_session)
      .where(seat_hold_sessions: { status: SeatHoldSession.statuses[:active] })
      .where("seat_hold_sessions.expires_at > ?", at)
  end

  def chronological_sales_window
    errors.add(:sales_end_at, "must be after sales start") if sales_start_at && sales_end_at && sales_end_at <= sales_start_at
    errors.add(:sales_start_at, "must be before the event ends") if sales_start_at && event&.ends_at && sales_start_at >= event.ends_at
    errors.add(:sales_end_at, "must be at or before the event end") if sales_end_at && event&.ends_at && sales_end_at > event.ends_at
  end

  def sales_window_contains_pricing_tiers
    tiers = pricing_tiers.time_based.to_a
    if sales_start_at
      offender = tiers.find { |tier| tier.starts_at && tier.starts_at < sales_start_at }
      if offender
        errors.add(:sales_start_at, "cannot open after the \"#{offender.name}\" price window starts")
      elsif (missed = tiers.find { |tier| tier.starts_at.nil? && tier.ends_at && tier.ends_at <= sales_start_at })
        errors.add(:sales_start_at, "cannot open at or after the \"#{missed.name}\" price window ends")
      end
    end
    if sales_end_at
      offender = tiers.find { |tier| tier.ends_at && tier.ends_at > sales_end_at }
      if offender
        errors.add(:sales_end_at, "cannot close before the \"#{offender.name}\" price window ends")
      elsif (missed = tiers.find { |tier| tier.ends_at.nil? && tier.starts_at && tier.starts_at >= sales_end_at })
        errors.add(:sales_end_at, "cannot close at or before the \"#{missed.name}\" price window starts")
      end
    end
  end

  def assign_registration_external_id
    RegistrationClassification.assign_external_id!(event)
  end

  def sold_quantity_within_capacity(validation_errors)
    return if quantity_sold.blank? || quantity_available.blank? || offline_overflow_quantity.nil?

    committed = quantity_sold
    committed += reserved_quantity(at: Time.current) if persisted?
    return if committed <= quantity_available + offline_overflow_quantity

    validation_errors.add(:quantity_available, "cannot be less than sold and actively held inventory")
  end

  # A 1–49¢ ticket whose fees the organizer absorbs costs the buyer under
  # Stripe's 50¢ minimum, so online checkout could never take the payment.
  def buyer_total_meets_card_minimum
    return unless event && price_cents.is_a?(Integer) && price_cents.between?(1, Commerce::OrderCreator::MINIMUM_CHARGE_CENTS - 1)
    return if Commerce::ServiceFee.for_event(event, price_cents).all_in_price_cents >= Commerce::OrderCreator::MINIMUM_CHARGE_CENTS

    errors.add(:base, MINIMUM_CARD_TOTAL_MESSAGE)
  end

  def door_allocation_within_capacity(validation_errors)
    return if door_allocation.nil? || quantity_available.nil? || door_allocation <= quantity_available

    validation_errors.add(:door_allocation, "cannot exceed total ticket inventory")
  end
end

# frozen_string_literal: true

# A code a buyer enters (or opens as /events/:slug?code=X) at checkout.
#
# `promo` codes discount tickets. `access` codes unlock hidden ticket types
# (TicketType#visibility "hidden") and may also discount them. Either kind can
# be limited to some ticket types, and counts its uses in orders or tickets.
# An order carries at most one code. See docs/ORGANIZER_ONBOARDING.md.
class PromoCode < ApplicationRecord
  include OperationalAuditable
  include PublicEventCacheBuster

  # Event pages say whether the event accepts codes (accepts_codes). Use
  # counts move with increment!, which runs no callbacks.
  busts_public_event_cache on: %i[create destroy]
  busts_public_event_cache on: :update,
    condition: -> { saved_change_to_active? || saved_change_to_starts_at? || saved_change_to_expires_at? }

  audits_operations :promo_code,
    fields: %w[event_id kind discount_type discount_value discount_scope max_uses usage_unit max_per_buyer active
      starts_at expires_at batch_id],
    observe: %w[code]

  belongs_to :event
  has_many :orders, dependent: :restrict_with_error
  has_many :promo_redemptions, dependent: :restrict_with_error
  has_many :promo_code_ticket_types, dependent: :destroy, autosave: true
  has_many :ticket_types, through: :promo_code_ticket_types

  KINDS = %w[promo access].freeze
  DISCOUNT_TYPES = %w[percentage fixed].freeze
  # "order": one discount on the eligible ticket subtotal (the original
  # behaviour). "ticket": the discount applies to each eligible ticket.
  DISCOUNT_SCOPES = %w[order ticket].freeze
  # What max_uses and max_per_buyer count: orders (the original behaviour) or tickets.
  USAGE_UNITS = %w[orders tickets].freeze
  CODE_FORMAT = /\A[A-Z0-9][A-Z0-9_-]*\z/
  MAX_CODE_LENGTH = 40

  validates :code, presence: true
  # Codes made before these rules can be longer or use other characters; they
  # keep working (and saving) until the organizer renames them.
  validates :code, length: { maximum: MAX_CODE_LENGTH },
    format: { with: CODE_FORMAT, message: "can use only letters, numbers, dashes and underscores" },
    if: -> { new_record? || will_save_change_to_code? }
  validates :code, uniqueness: { scope: :event_id, case_sensitive: false }
  validates :kind, inclusion: { in: KINDS }
  validates :discount_type, inclusion: { in: DISCOUNT_TYPES }
  validates :discount_scope, inclusion: { in: DISCOUNT_SCOPES }
  validates :usage_unit, inclusion: { in: USAGE_UNITS }
  validates :discount_value, presence: true, numericality: { only_integer: true, greater_than_or_equal_to: 0, less_than_or_equal_to: 2_147_483_647 }
  validates :discount_value, numericality: { greater_than: 0 }, if: :promo?
  validates :discount_value, numericality: { less_than_or_equal_to: 100 }, if: :percentage?
  validates :max_uses, numericality: { only_integer: true, greater_than: 0 }, allow_nil: true
  validates :max_per_buyer, numericality: { only_integer: true, greater_than: 0 }, allow_nil: true
  validate :chronological_redemption_window
  validate :ticket_types_belong_to_event
  validate :ticket_types_not_roster_reserved
  validate :access_code_unlocks_ticket_types
  validate :usage_unit_fixed_after_redemption

  before_validation :normalize_code

  scope :active_codes, -> {
    where(active: true)
      .where("starts_at IS NULL OR starts_at <= ?", Time.current)
      .where("expires_at IS NULL OR expires_at > ?", Time.current)
  }

  def self.normalize(value)
    value.is_a?(String) ? value.strip.upcase.presence : nil
  end

  # Ticket types a buyer-entered code unlocks right now: an access code that
  # is active, inside its window and not used up. Anything else unlocks none.
  def self.unlocked_ticket_type_ids(event, raw_code, at: Time.current)
    code = normalize(raw_code)
    return [] unless code

    promo = event.promo_codes.includes(:promo_code_ticket_types).find_by(code: code, kind: "access")
    promo && promo.unavailable_code(at: at).nil? ? promo.scoped_ticket_type_ids : []
  end

  def self.normalized_buyer_email(email)
    email.to_s.strip.downcase
  end

  def promo?
    kind == "promo"
  end

  def access?
    kind == "access"
  end

  def percentage?
    discount_type == "percentage"
  end

  def fixed?
    discount_type == "fixed"
  end

  def per_ticket?
    discount_scope == "ticket"
  end

  def counts_tickets?
    usage_unit == "tickets"
  end

  def discounts?
    discount_value.to_i.positive?
  end

  def scoped_ticket_type_ids
    @scoped_ticket_type_ids ||= if promo_code_ticket_types.loaded?
      promo_code_ticket_types.map(&:ticket_type_id).sort
    else
      promo_code_ticket_types.order(:ticket_type_id).pluck(:ticket_type_id)
    end
  end

  def scoped?
    scoped_ticket_type_ids.any?
  end

  # An access code applies only to the ticket types it names, so it never
  # becomes event-wide. TicketType restricts deleting a type a code names.
  def applies_to?(ticket_type_id)
    return scoped_ticket_type_ids.include?(ticket_type_id.to_i) if access?

    !scoped? || scoped_ticket_type_ids.include?(ticket_type_id.to_i)
  end

  # Only access codes reveal and sell hidden ticket types.
  def unlocks?(ticket_type_id)
    access? && scoped_ticket_type_ids.include?(ticket_type_id.to_i)
  end

  def window_open?(at: Time.current)
    active? && (starts_at.nil? || starts_at <= at) && (expires_at.nil? || expires_at > at)
  end

  def usable?
    window_open? && (max_uses.nil? || current_uses < max_uses)
  end

  UNAVAILABLE_MESSAGES = {
    "inactive" => "This code is no longer active",
    "not_started" => "This code is not active yet",
    "expired" => "This code has expired",
    "used_up" => "This code has reached its usage limit"
  }.freeze

  # Why a buyer cannot use this code right now (a key of UNAVAILABLE_MESSAGES), or nil.
  def unavailable_code(at: Time.current)
    if !active?
      "inactive"
    elsif starts_at && starts_at > at
      "not_started"
    elsif expires_at && expires_at <= at
      "expired"
    elsif max_uses && current_uses >= max_uses
      "used_up"
    end
  end

  def unavailable_reason(at: Time.current)
    UNAVAILABLE_MESSAGES[unavailable_code(at: at)]
  end

  # Discount in cents for a given subtotal: the original order-level rule,
  # used when a code is applied to the whole ticket subtotal.
  def calculate_discount(subtotal_cents)
    return 0 unless usable?

    order_discount(subtotal_cents)
  end

  # Per-line discounts for [{ ticket_type_id:, unit_price_cents:, quantity: }].
  # Lines outside the code's ticket types get 0. Per-order codes spread one
  # discount over the eligible lines by subtotal; per-ticket codes take the
  # discount off each eligible ticket, never below its price.
  def line_discounts(lines)
    eligible = lines.map { |line| applies_to?(line[:ticket_type_id]) && line[:unit_price_cents].to_i.positive? }
    return Array.new(lines.length, 0) unless discounts?

    if per_ticket?
      lines.each_with_index.map do |line, index|
        next 0 unless eligible[index]

        unit = line[:unit_price_cents].to_i
        unit_discount = percentage? ? (unit * discount_value / 100.0).round : [discount_value, unit].min
        unit_discount * line[:quantity].to_i
      end
    else
      indexes = eligible.each_index.select { |index| eligible[index] }
      subtotals = indexes.map { |index| lines[index][:unit_price_cents].to_i * lines[index][:quantity].to_i }
      allocated = Commerce::MoneyAllocator.call(order_discount(subtotals.sum), subtotals)
      result = Array.new(lines.length, 0)
      indexes.each_with_index { |line_index, position| result[line_index] = allocated[position] }
      result
    end
  end

  # Tickets this code counts: a promo code counts only the tickets it can
  # discount (in scope and not free); an access code counts every ticket it
  # applies to, free ones included, since it is what let the buyer in.
  def eligible_ticket_quantity(lines)
    lines.sum { |line| counts_line?(line) ? line[:quantity].to_i : 0 }
  end

  # Units one order consumes from max_uses and max_per_buyer.
  def units_for(ticket_quantity)
    counts_tickets? ? ticket_quantity : 1
  end

  # Reserved (pending checkout) and finalized redemptions, in this code's unit.
  def reserved_and_finalized_uses
    promo_redemptions.capacity_consuming.sum(:units)
  end

  # Units this buyer already holds or used: matched by normalized email, by
  # the signed-in account, or by that account's email (so guest orders placed
  # before signing in still count). Plus-addressed variants (a+1@x) are
  # distinct emails on purpose: rewriting them would merge real addresses on
  # providers where "+" is not an alias.
  def buyer_units(email:, user: nil)
    emails = [self.class.normalized_buyer_email(email)]
    emails << self.class.normalized_buyer_email(user.email) if user&.email.present?
    orders = Order.where("LOWER(BTRIM(orders.buyer_email)) IN (?)", emails.uniq)
    orders = orders.or(Order.where(user_id: user.id)) if user
    promo_redemptions.capacity_consuming.where(order_id: orders.select(:id)).sum(:units)
  end

  def description
    amount = percentage? ? "#{discount_value}%" : UsdMoney.format_cents(discount_value)
    return nil unless discounts?

    per_ticket? ? "#{amount} off each ticket" : "#{amount} off"
  end

  # Ticket type links are rows of their own, so the column audit misses them.
  def record_ticket_type_change!(ticket_type_ids)
    record_operational_audit!(action: "promo_code.updated",
      metadata: { changed_fields: ["ticket_type_ids"], ticket_type_ids: ticket_type_ids.join(",") })
  end

  # One entry for a generated batch instead of one per code.
  def record_bulk_generation!(count)
    record_operational_audit!(action: "promo_code.bulk_generated",
      after_data: attributes.slice(*operational_audit_fields),
      metadata: { code_count: count, ticket_type_ids: scoped_ticket_type_ids.join(",") })
  end

  def reload(*)
    @scoped_ticket_type_ids = nil
    super
  end

  private

  def counts_line?(line)
    applies_to?(line[:ticket_type_id]) && (access? || line[:unit_price_cents].to_i.positive?)
  end

  def order_discount(subtotal_cents)
    return 0 unless discounts?

    if percentage?
      (subtotal_cents * discount_value / 100.0).round
    else
      [discount_value, subtotal_cents].min # Can't discount more than subtotal
    end
  end

  def chronological_redemption_window
    errors.add(:expires_at, "must be after the start") if starts_at && expires_at && expires_at <= starts_at
  end

  def ticket_types_belong_to_event
    return if promo_code_ticket_types.all? { |link| link.ticket_type.nil? || link.ticket_type.event_id == event_id }

    errors.add(:ticket_types, "must belong to this event")
  end

  def ticket_types_not_roster_reserved
    active_links = promo_code_ticket_types.reject(&:marked_for_destruction?)
    type_ids = active_links.filter_map(&:ticket_type_id)
    return if type_ids.empty?
    return unless RosterEventConfiguration.where(ticket_type_id: type_ids).exists?

    errors.add(:ticket_types, "cannot include a reserved participant roster ticket type")
  end

  def access_code_unlocks_ticket_types
    return unless access?
    return if promo_code_ticket_types.reject(&:marked_for_destruction?).any?

    errors.add(:base, "Choose at least one ticket type for an access code to unlock")
  end

  # Each redemption stored its units in the unit at the time, so switching
  # between orders and tickets would miscount every later use.
  def usage_unit_fixed_after_redemption
    return unless persisted? && will_save_change_to_usage_unit? && promo_redemptions.exists?

    errors.add(:usage_unit, "cannot change after the code has been used")
  end

  def normalize_code
    self.code = code&.strip&.upcase
  end
end

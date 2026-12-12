# frozen_string_literal: true

class InventoryAllocation < ApplicationRecord
  include OperationalAuditable
  include PublicEventCacheBuster

  PURPOSES = %w[sponsor team host_class comps box_office other].freeze
  AUDIT_FIELDS = %w[ticket_type_id quantity purpose auto_release_at issued_quantity released_quantity corrected_quantity sponsor_package_id].freeze

  UNSETTLED_SQL = "inventory_allocations.quantity > inventory_allocations.issued_quantity + inventory_allocations.released_quantity".freeze

  # A pending checkout already contributes its full quantity to EventCapacity.
  # Subtract its allocation draws while that checkout still holds inventory.
  COMMITTED_SQL = <<~SQL.squish.freeze
    inventory_allocations.quantity - inventory_allocations.issued_quantity - inventory_allocations.released_quantity -
    COALESCE((SELECT SUM(draws.quantity) FROM inventory_allocation_draws draws
      JOIN inventory_holds ON inventory_holds.id = draws.inventory_hold_id
      WHERE draws.inventory_allocation_id = inventory_allocations.id
        AND inventory_holds.status = 0 AND inventory_holds.expires_at > :at), 0)
  SQL

  COMMITTED_SUM_SQL = "SUM(#{COMMITTED_SQL})".freeze

  RAW_UNASSIGNED_SQL = <<~SQL.squish.freeze
    (#{COMMITTED_SQL}) - COALESCE((SELECT SUM(entries.quantity) FROM guest_list_entries entries
      WHERE entries.inventory_allocation_id = inventory_allocations.id AND NOT entries.redeemed), 0)
  SQL

  UNASSIGNED_SQL = "GREATEST((#{RAW_UNASSIGNED_SQL}) - inventory_allocations.offline_reserved_quantity, 0)".freeze

  UNASSIGNED_SELECT_SQL = "#{UNASSIGNED_SQL} AS unassigned_quantity".freeze
  UNASSIGNED_POSITIVE_SQL = "#{UNASSIGNED_SQL} > 0".freeze

  LINKED_WRITE_ERROR = "Manage this linked hold from its sponsor package.".freeze

  belongs_to :sponsor_package, optional: true
  belongs_to :ticket_type
  has_many :inventory_allocation_draws, dependent: :restrict_with_error
  has_many :tickets, dependent: :restrict_with_error
  has_many :guest_list_entries, dependent: :restrict_with_error
  delegate :event, to: :ticket_type

  normalizes :sales_location, with: ->(value) { value.strip.presence }

  audits_operations :inventory_allocation, fields: AUDIT_FIELDS, observe: %w[name sales_location]
  busts_public_event_cache

  normalizes :name, with: ->(value) { value.strip }
  validates :name, presence: true, length: { maximum: 120 }
  validates :purpose, inclusion: { in: PURPOSES }
  validates :quantity, numericality: { only_integer: true, greater_than: 0, less_than_or_equal_to: 2_147_483_647 }
  validate :valid_location, if: -> { new_record? || will_save_change_to_sales_location? }
  validate :location_requires_box_office, if: -> { will_save_change_to_purpose? || will_save_change_to_sales_location? }
  validate :roster_reserved_invariants, on: :update
  before_destroy :require_unused, prepend: true

  scope :unsettled, -> { where(UNSETTLED_SQL) }
  scope :due_for_release, ->(at:, cutoff:) {
    unsettled
      .where(auto_release_at: ..cutoff)
      .where(Arel.sql(UNASSIGNED_POSITIVE_SQL, at: at))
      .where.not(id: RosterEventConfiguration.select(:bulk_inventory_allocation_id))
      .where.not(id: RosterEventConfiguration.select(:late_inventory_allocation_id))
  }

  scope :box_office, -> { where(purpose: "box_office") }
  scope :for_location, ->(location) {
    where("inventory_allocations.sales_location IS NULL OR LOWER(inventory_allocations.sales_location) = ?", location.to_s.downcase)
  }

  def self.committed_sql(at)
    sanitize_sql_array([COMMITTED_SQL, { at: at }])
  end

  def self.unassigned_sql(at)
    sanitize_sql_array([UNASSIGNED_SQL, { at: at }])
  end

  def self.committed_by(group, at: Time.current)
    self.group(group).sum(Arel.sql(committed_sql(at))).transform_values(&:to_i)
  end

  def pending_quantity(at: Time.current)
    inventory_allocation_draws.joins(:inventory_hold)
      .merge(InventoryHold.active.where("inventory_holds.expires_at > ?", at)).sum(:quantity)
  end

  def guest_quantity
    guest_list_entries.unredeemed.sum(:quantity)
  end

  def raw_remaining_quantity(at: Time.current)
    quantity - issued_quantity - released_quantity - pending_quantity(at: at) - guest_quantity
  end

  def remaining_quantity(at: Time.current)
    [raw_remaining_quantity(at: at) - offline_reserved_quantity, 0].max
  end

  def report
    pending = pending_quantity
    guests = guest_quantity
    returned = if issued_quantity.zero?
      0
    else
      tickets.cancelled
        .where.not(id: SponsorCompCorrection.select(:old_ticket_id))
        .where("cancellation_reason IS DISTINCT FROM 'comp_corrected'")
        .count
    end
    { id: id, ticket_type_id: ticket_type_id, name: name, purpose: purpose, sales_location: sales_location,
      auto_release_at: auto_release_at, sponsor_package_id: sponsor_package_id, quantity: quantity, issued_quantity: issued_quantity,
      returned_quantity: returned, net_issued_quantity: issued_quantity - returned,
      corrected_quantity: corrected_quantity,
      deletable: deletable?,
      released_quantity: released_quantity, pending_quantity: pending, guest_quantity: guests,
      offline_reserved_quantity: offline_reserved_quantity,
      manually_releasable_quantity: quantity - issued_quantity - released_quantity - pending - guests,
      remaining_quantity: [quantity - issued_quantity - released_quantity - pending - guests - offline_reserved_quantity, 0].max }
  end

  def roster_reserved?
    persisted? && RosterEventConfiguration.where(
      "bulk_inventory_allocation_id = :id OR late_inventory_allocation_id = :id",
      id: id
    ).exists?
  end

  def deletable?
    sponsor_package_id.nil? && !roster_reserved? && issued_quantity.zero? && offline_reserved_quantity.zero? && !guest_list_entries.exists? && !inventory_allocation_draws.exists?
  end

  private

  def valid_location
    return if sales_location.blank?
    return if event.find_box_office_location(sales_location)

    errors.add(:sales_location, :invalid)
  end

  def location_requires_box_office
    errors.add(:sales_location, "requires a box office hold") if sales_location.present? && purpose != "box_office"
  end

  def require_unused
    if roster_reserved?
      errors.add(:base, "Reserved participant roster holds cannot be deleted.")
      throw :abort
    end
    return if deletable?

    errors.add(:base, sponsor_package_id ? LINKED_WRITE_ERROR : "Only holds without issued tickets, checkout draws, or guest assignments can be deleted.")
    throw :abort
  end

  def roster_reserved_invariants
    return unless roster_reserved?

    if will_save_change_to_ticket_type_id?
      errors.add(:ticket_type_id, "cannot be changed on a reserved participant roster hold")
    end
    if will_save_change_to_purpose?
      errors.add(:purpose, "cannot be changed on a reserved participant roster hold")
    end
    if will_save_change_to_sales_location? && sales_location.present?
      errors.add(:sales_location, "cannot be set on a reserved participant roster hold")
    end
    if will_save_change_to_auto_release_at? && auto_release_at.present?
      errors.add(:auto_release_at, "cannot be scheduled on a reserved participant roster hold")
    end
  end

  def operational_audit_action(operation)
    if operation == :update
      return "inventory_allocation.issued" if saved_change_to_issued_quantity?
      return "inventory_allocation.released" if saved_change_to_released_quantity?
      return "inventory_allocation.corrected" if saved_change_to_corrected_quantity?
    end

    super
  end
end

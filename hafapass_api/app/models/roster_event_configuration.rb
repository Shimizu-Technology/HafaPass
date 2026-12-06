# frozen_string_literal: true

class RosterEventConfiguration < ApplicationRecord
  belongs_to :organization
  belongs_to :event
  belongs_to :ticket_type
  belongs_to :bulk_inventory_allocation, class_name: "InventoryAllocation"
  belongs_to :late_inventory_allocation, class_name: "InventoryAllocation"
  belongs_to :configured_by, class_name: "User"
  has_many :roster_commit_runs, dependent: :restrict_with_error
  has_many :roster_manual_requests, dependent: :restrict_with_error

  validates :event_id, uniqueness: true
  validates :ticket_type_id, uniqueness: true
  validates :bulk_inventory_allocation_id, uniqueness: true
  validates :late_inventory_allocation_id, uniqueness: true
  validate :consistent_event_and_holds

  def paused?
    paused_at.present?
  end

  def reserved_allocation_ids
    [bulk_inventory_allocation_id, late_inventory_allocation_id].compact
  end

  def effective_cutoff_at
    RosterImports::Config.issuance_cutoff_at(event: event, config: self)
  end

  def cutoff_passed?(at: Time.current)
    cutoff = effective_cutoff_at
    cutoff.present? && at >= cutoff
  end

  private

  def consistent_event_and_holds
    if bulk_inventory_allocation_id.present? && bulk_inventory_allocation_id == late_inventory_allocation_id
      errors.add(:late_inventory_allocation_id, "must be a different hold from the bulk issuance hold")
    end

    if event && organization_id.present? && event.organization_id != organization_id
      errors.add(:event, "must belong to the configured organization")
    end

    if ticket_type && event_id.present? && ticket_type.event_id != event_id
      errors.add(:ticket_type, "must belong to the configured event")
    end

    if bulk_inventory_allocation && ticket_type_id.present? && bulk_inventory_allocation.ticket_type_id != ticket_type_id
      errors.add(:bulk_inventory_allocation, "must belong to the reserved roster ticket type")
    end

    if late_inventory_allocation && ticket_type_id.present? && late_inventory_allocation.ticket_type_id != ticket_type_id
      errors.add(:late_inventory_allocation, "must belong to the reserved roster ticket type")
    end
  end
end

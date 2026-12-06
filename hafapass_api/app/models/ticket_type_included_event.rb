# frozen_string_literal: true

class TicketTypeIncludedEvent < ApplicationRecord
  belongs_to :ticket_type
  belongs_to :included_event, class_name: "Event"

  validates :included_event_id, uniqueness: { scope: :ticket_type_id }
  validates :position, numericality: { only_integer: true, greater_than_or_equal_to: 0 }
  validate :validate_locked_topology

  before_update :preserve_previous_night_stock_history, if: -> { will_save_change_to_included_event_id? || will_save_change_to_ticket_type_id? }
  before_destroy :ensure_removable
  after_create :sync_ticket_type_pass_flag
  after_destroy :sync_ticket_type_pass_flag

  private

  def validate_locked_topology
    type = ticket_type
    night = included_event
    return unless type && night

    parent = type.event
    previous_type = nil
    previous_night = nil

    if type.persisted? && night.persisted?
      observed_parent_id = type.event_id
      target_type_id = ticket_type_id
      target_night_id = included_event_id
      previous_type_id = persisted? ? ticket_type_id_in_database : nil
      previous_night_id = persisted? ? included_event_id_in_database : nil
      previous_parent_id = if previous_type_id && previous_type_id != target_type_id
        TicketType.where(id: previous_type_id).pick(:event_id)
      end

      event_ids = [observed_parent_id, previous_parent_id, previous_night_id, target_night_id].compact.uniq
      locked_events = Event.where(id: event_ids).order(:id).lock("FOR NO KEY UPDATE").index_by(&:id)
      type_ids = [previous_type_id, target_type_id].compact.uniq
      locked_types = TicketType.where(id: type_ids).order(:id).lock.index_by(&:id)

      type = locked_types[target_type_id]
      unless type && type.event_id == observed_parent_id
        errors.add(:ticket_type, "changed event. Refresh and try again.")
        return
      end

      if previous_type_id && previous_type_id != target_type_id
        previous_type = locked_types[previous_type_id]
        unless previous_type && locked_events.key?(previous_type.event_id)
          errors.add(:ticket_type, "changed event. Refresh and try again.")
          return
        end
      elsif persisted?
        previous_type = type
      end

      parent = locked_events[type.event_id]
      night = locked_events[target_night_id]
      previous_night = locked_events[previous_night_id] if previous_night_id
      return unless parent && night

      if persisted? && (previous_night_id != target_night_id || previous_type_id != target_type_id)
        if previous_type && (previous_type.quantity_sold.positive? || active_inventory_reservation?(previous_type))
          errors.add(:base, "Included events cannot be removed once passes have been sold or held")
          return
        end
      end
    end

    return unless parent && night

    validate_same_organization(parent, night)
    validate_not_parent_event(parent, night)
    validate_events_are_general_admission(parent, night)
    validate_no_nested_passes(parent, night)
    validate_registration_cannot_have_pass_admissions(type, parent, night)
    if new_record?
      validate_cannot_convert_used_ticket_type_to_pass(type)
      validate_no_active_holds_when_adding_included_event(type)
    end
  end

  def validate_same_organization(parent, night)
    return if night.organization_id == parent.organization_id

    errors.add(:included_event, "must belong to the same organization as the pass event")
  end

  def validate_not_parent_event(parent, night)
    return unless night.id.present? && parent.id.present? && night.id == parent.id

    errors.add(:included_event, "cannot be the pass event itself")
  end

  def validate_events_are_general_admission(parent, night)
    parent_seated = parent.persisted? ? EventSeatingConfiguration.where(event_id: parent.id).exists? : parent.event_seating_configuration.present?
    if parent_seated
      errors.add(:ticket_type, "cannot be a multi-night pass on an event with assigned seating")
    end

    night_seated = night.persisted? ? EventSeatingConfiguration.where(event_id: night.id).exists? : night.event_seating_configuration.present?
    if night_seated
      errors.add(:included_event, "cannot use assigned seating when included in a multi-night pass")
    end
  end

  def validate_no_nested_passes(parent, night)
    if TicketType.where(event_id: night.id, is_pass: true).exists? ||
        TicketTypeIncludedEvent.joins(:ticket_type).where(ticket_types: { event_id: night.id }).exists?
      errors.add(:included_event, "cannot itself contain multi-night pass ticket types")
    end

    if TicketTypeIncludedEvent.where(included_event_id: parent.id).exists?
      errors.add(:ticket_type, "belongs to an event that is already included in another multi-night pass")
    end
  end

  def validate_registration_cannot_have_pass_admissions(type, parent, night)
    if type.registration_kind? || parent.registration_without_door? || night.registration_without_door?
      errors.add(:base, "Registration events and team-entry products cannot be part of a multi-night pass")
    end
  end

  def validate_cannot_convert_used_ticket_type_to_pass(type)
    return if type.is_pass?
    return unless type.quantity_sold.positive? ||
      type.tickets.exists? ||
      active_inventory_reservation?(type)

    errors.add(:ticket_type, "cannot be converted into a multi-night pass after tickets have been sold or held")
  end

  def validate_no_active_holds_when_adding_included_event(type)
    return unless type.is_pass?
    return unless active_inventory_reservation?(type)

    errors.add(:base, "Included events cannot be added while pass checkouts are in progress")
  end

  def preserve_previous_night_stock_history
    previous_type_id = ticket_type_id_in_database
    previous_night_id = included_event_id_in_database
    return unless previous_type_id && previous_night_id

    previous_type = TicketType.find_by(id: previous_type_id)
    previous_night = Event.find_by(id: previous_night_id)
    preserve_night_stock_history!(previous_night, previous_type)
  end

  def ensure_removable
    persisted_type_id = ticket_type_id_in_database || ticket_type_id
    persisted_night_id = included_event_id_in_database || included_event_id
    seller_id = TicketType.where(id: persisted_type_id).pick(:event_id) || ticket_type&.event_id

    events = Event.where(id: [seller_id, persisted_night_id].compact.uniq).order(:id).lock("FOR NO KEY UPDATE").index_by(&:id)
    locked_type = TicketType.lock.find_by(id: persisted_type_id)
    unless locked_type && locked_type.event_id == seller_id
      errors.add(:ticket_type, "changed event. Refresh and try again.")
      throw(:abort)
    end

    if locked_type.quantity_sold.positive? || active_inventory_reservation?(locked_type)
      errors.add(:base, "Included events cannot be removed once passes have been sold or held")
      throw(:abort)
    end

    preserve_night_stock_history!(events[persisted_night_id], locked_type)
  end

  def preserve_night_stock_history!(night, type)
    return unless night && night.first_stock_reserved_at.nil? && type

    pass_reserved_at = RegistrationStockHistory.historical_reservation_at(type)
    return unless pass_reserved_at

    earliest = [RegistrationStockHistory.historical_reservation_at(night), pass_reserved_at].compact.min
    RegistrationStockHistory.stamp!(events: [night], at: earliest)
    night.first_stock_reserved_at = earliest
  end

  def active_inventory_reservation?(type = ticket_type)
    type.inventory_holds.active.exists? ||
      type.waitlist_offers.holding_inventory.exists? ||
      type.inventory_allocations.where("quantity > issued_quantity + released_quantity").exists?
  end

  def sync_ticket_type_pass_flag
    return if destroyed_by_association || ticket_type.nil? || ticket_type.destroyed?

    should_be_pass = TicketTypeIncludedEvent.where(ticket_type_id: ticket_type_id).exists?
    if TicketType.where(id: ticket_type_id).where.not(is_pass: should_be_pass).update_all(is_pass: should_be_pass).positive?
      ticket_type.is_pass = should_be_pass
      ticket_type.clear_attribute_changes([:is_pass])
    end
  end
end

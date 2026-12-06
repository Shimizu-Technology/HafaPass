# frozen_string_literal: true

require "time"

class RegistrationClassification
  CAPABILITY = :registration_classification
  DRAIN_TIMESTAMP = /\A\d{4}-\d{2}-\d{2}T(?:[01]\d|2[0-3]):[0-5]\d:[0-5]\d(?:\.\d{1,6})?(?:Z|[+-](?:[01]\d|2[0-3]):[0-5]\d)\z/
  REGISTRATION_PASS_ERROR = "Registration events cannot be part of a multi-night pass"

  def self.drained_at
    value = ENV["HAFAPASS_REGISTRATION_STAMPERS_DRAINED_AT"]
    return unless value&.match?(DRAIN_TIMESTAMP)

    Date.iso8601(value.first(10))
    cutoff = Time.iso8601(value)
    cutoff if cutoff <= Rails.configuration.x.registration_process_booted_at && cutoff <= Time.current
  rescue ArgumentError
    nil
  end

  def self.enabled?(organization_id)
    LaunchCapabilities.enabled?(CAPABILITY, organization_id: organization_id)
  end

  def self.assign_external_id!(event)
    return if event.external_id.present?

    Event.where(id: event.id, external_id: nil).update_all(external_id: SecureRandom.uuid)
  end

  def self.backfill_identity?(event)
    return true if event.registration_only?
    return false unless drained_at

    event.doors_open_at.nil? && event.event_series_memberships.registration.exists? &&
      !event.event_series_memberships.where.not(role: :registration).exists? &&
      !event.pass_inclusions.exists? && !event.ticket_types.where(is_pass: true).exists?
  end

  def initialize(record)
    @record = record
    @errors = record.errors
  end

  def validate_event
    immutable(:first_stock_reserved_at)
    immutable(:external_id)
    classification_changed = @record.will_save_change_to_registration_only?
    return unless classification_changed || @record.will_save_change_to_doors_open_at?

    current = Event.lock("FOR NO KEY UPDATE").find(@record.id) if @record.persisted?
    event = current || @record
    registration_only = effective_value(event, :registration_only)
    registration_series = event.event_series_memberships.registration.exists?
    if classification_changed
      if current
        if registration_only != current.registration_only
          return unless change_allowed?(current, :registration_only, event.organization_id)
        end
      else
        return unless writer_enabled?(:registration_only, event.organization_id)
      end
      if registration_only && event.event_series_memberships.where.not(role: :registration).exists?
        @errors.add(:registration_only, "requires every series role to be Registration")
      end
      if !registration_only && !registration_series &&
          event.ticket_types.where(kind: "registration").exists?
        @errors.add(:registration_only, "is required while this event has team-entry products")
      end
    end
    if registration_only || (registration_series && event.external_id.present?)
      validate_doorless(event, doors_open_at: effective_value(event, :doors_open_at))
    end
  end

  def validate_type
    immutable(:first_stock_reserved_at)
    changes = @record.changes_to_save.slice(*TicketType::INVENTORY_SETUP_FIELDS).transform_values(&:last)
    return if @record.persisted? && changes.empty?

    if @record.new_record?
      type = @record
      if type.pass? || type.registration_kind?
        event = type.event_id ? Event.lock("FOR NO KEY UPDATE").find_by(id: type.event_id) : type.event
      end
      if type.registration_kind?
        unless event&.persisted?
          @errors.add(:event, :required)
          return
        end
        return unless writer_enabled?(:kind, event.organization_id)
      end
      EventSeatingConfiguration.lock_for_events!(type.event_id) if type.event_id
      if type.pass? && event&.persisted?
        if EventSeatingConfiguration.where(event_id: event.id).exists?
          @errors.add(:is_pass, "cannot be a multi-night pass on an event with assigned seating")
        end
        if TicketTypeIncludedEvent.where(included_event_id: event.id).exists?
          @errors.add(:is_pass, "belongs to an event that is already included in another multi-night pass")
        end
      end
    else
      previous_event_id = @record.event_id_in_database
      proposed_event_id = changes.fetch("event_id", previous_event_id)
      events = Event.where(id: [previous_event_id, proposed_event_id]).order(:id).lock("FOR NO KEY UPDATE").index_by(&:id)
      type = TicketType.lock.find_by(id: @record.id)
      unless type && type.event_id == previous_event_id
        @errors.add(:event, "changed. Refresh and try again.")
        return
      end

      event = events[proposed_event_id]
      unless event
        @errors.add(:event, :required)
        return
      end
      proposed_kind = changes.fetch("kind", type.kind)
      reparenting = previous_event_id != proposed_event_id
      if reparenting && (type.registration_kind? || proposed_kind == "registration")
        @errors.add(:event, "cannot move a team-entry product to another event")
        return
      end
      if reparenting
        EventSeatingConfiguration.lock_for_events!([previous_event_id, proposed_event_id])
      end
      if type.kind != proposed_kind
        return unless change_allowed?(type, :kind, event.organization_id)
      end
      type.assign_attributes(changes)
      if reparenting && type.event_seats.exists?
        @errors.add(:event, "cannot move a ticket type with assigned seats to another event")
      end
      if type.pass? || type.ticket_type_included_events.exists?
        target_field = reparenting ? :event : :is_pass
        if EventSeatingConfiguration.where(event_id: event.id).exists?
          @errors.add(target_field, "cannot be a multi-night pass on an event with assigned seating")
        end
        if type.ticket_type_included_events.where(included_event_id: event.id).exists?
          @errors.add(:event, "cannot be an included night of the same pass")
        end
        if TicketTypeIncludedEvent.where(included_event_id: event.id).exists?
          @errors.add(target_field, "belongs to an event that is already included in another multi-night pass")
        end
        if reparenting && events[previous_event_id]&.organization_id != event.organization_id &&
            type.ticket_type_included_events.exists?
          @errors.add(:event, "must belong to the same organization as its included events")
        end
      end
    end
    type.validate_inventory_setup(@errors)
    unless type.registration_kind?
      if event&.registration_without_door? && (type.pass? || type.ticket_type_included_events.exists?)
        @errors.add(:base, REGISTRATION_PASS_ERROR)
      end
      return
    end

    unless event.registration_event? && !event.event_series_memberships.where.not(role: :registration).exists?
      @errors.add(:kind, "requires a registration-only event or a Registration series role")
    end
    if type.pass? || type.admissions_per_night != 1 || type.ticket_type_included_events.exists?
      @errors.add(:kind, "cannot be a multi-night pass")
    end
    if type.door_allocation.to_i.positive? || type.offline_overflow_quantity.to_i.positive? || type.event_seats.exists?
      @errors.add(:kind, "cannot have a door allocation, offline overflow or assigned seats")
    end
    validate_doorless(event, except_type_id: type.id)
  end

  def validate_membership(destroying: false)
    membership = @record
    return unless destroying || membership.new_record? ||
      %w[event_id event_series_id role].any? { |field| membership.will_save_change_to_attribute?(field) }

    previous = EventSeriesMembership.find_by(id: membership.id) if membership.persisted?
    event_ids = [previous&.event_id, (membership.event_id unless destroying)].compact.uniq
    events = Event.where(id: event_ids).order(:id).lock("FOR NO KEY UPDATE").index_by(&:id)
    series_ids = [previous&.event_series_id, (membership.event_series_id unless destroying)].compact.uniq
    series = EventSeries.where(id: series_ids).order(:id).lock("FOR NO KEY UPDATE").index_by(&:id)
    if previous
      saved = EventSeriesMembership.lock.find_by(id: previous.id)
      if !saved || [saved.event_id, saved.event_series_id, saved.role] != [previous.event_id, previous.event_series_id, previous.role] ||
          [previous.event_id, previous.event_series_id, previous.role] !=
            [membership.event_id_in_database, membership.event_series_id_in_database, membership.role_in_database]
        @errors.add(:base, "Series membership changed. Refresh and try again.")
        return
      end
    end

    if previous && !destroying && events[previous.event_id]&.organization_id != events[membership.event_id]&.organization_id
      @errors.add(:event, "cannot move a membership to another organization")
      return
    end

    events.each_value do |event|
      adding = !destroying && membership.event_id == event.id
      other_roles = event.event_series_memberships.where.not(id: membership.id)
      has_team_types = event.ticket_types.where(kind: "registration").exists?
      registration_series = other_roles.registration.exists?
      if adding && (event.registration_only? || has_team_types || registration_series) && !membership.registration?
        @errors.add(:role, "must be Registration for an event configured for team entries")
      end
      if adding && series[membership.event_series_id]&.organization_id != event.organization_id
        @errors.add(:event, "must belong to the same organization as the event series")
      end
      if has_team_types && !event.registration_only? &&
          !(adding && membership.registration?) && !registration_series
        @errors.add(:role, "is required while this event has team-entry products")
      end
      registration_change = event.registration_only? || previous&.registration? && previous.event_id == event.id ||
        registration_series || adding && membership.registration?
      next unless registration_change
      next unless change_allowed?(event, :role, event.organization_id)

      if adding && membership.registration?
        @errors.add(:role, "requires every series role to be Registration") if other_roles.where.not(role: :registration).exists?
        validate_doorless(event)
      end
    end
  end

  private

  # A partial update writes only dirty fields. All other values come from
  # the row we locked, even when the caller loaded its model before a commit.
  def effective_value(current, field)
    @record.will_save_change_to_attribute?(field) ? @record[field] : current[field]
  end

  def immutable(field)
    @errors.add(field, "is assigned by the system") if @record.will_save_change_to_attribute?(field)
  end

  def writer_enabled?(field, organization_id)
    return true if self.class.enabled?(organization_id)

    @errors.add(field, "Registration classification is not available")
    false
  end

  def change_allowed?(record, field, organization_id)
    return false unless writer_enabled?(field, organization_id)

    EventSeatingConfiguration.lock_for_events!(record.id) if record.is_a?(Event)
    if RegistrationStockHistory.historical_reservation_at(record)
      @errors.add(field, "cannot change after stock has been reserved")
      return false
    end
    return true if RegistrationStockHistory.verified_unused?(record, cutoff: self.class.drained_at)

    @errors.add(field, "cannot change until prior stock history has been verified")
    false
  end

  def validate_doorless(event, doors_open_at: event.doors_open_at, except_type_id: nil)
    @errors.add(:base, "Remove the doors-open time before configuring a registration event") if doors_open_at.present?
    other_passes = event.ticket_types.where(is_pass: true)
    other_passes = other_passes.where.not(id: except_type_id) if except_type_id
    if event.pass_inclusions.exists? || other_passes.exists?
      @errors.add(:base, REGISTRATION_PASS_ERROR)
    end
  end
end

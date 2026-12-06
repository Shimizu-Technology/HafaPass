# frozen_string_literal: true

require "time"

class RegistrationClassification
  CAPABILITY = :registration_classification

  def self.drained_at
    value = ENV["HAFAPASS_REGISTRATION_STAMPERS_DRAINED_AT"]
    return unless value&.match?(/(?:Z|[+-]\d\d:\d\d)\z/)

    cutoff = Time.iso8601(value)
    cutoff if cutoff <= Time.current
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

  def initialize(record)
    @record = record
    @errors = record.errors
  end

  def validate_event
    immutable(:first_stock_reserved_at)
    immutable(:external_id)
    classification_changed = @record.will_save_change_to_registration_only?
    return unless classification_changed || @record.will_save_change_to_doors_open_at?

    event = @record
    current = Event.lock("FOR NO KEY UPDATE").find(event.id) if event.persisted?
    if classification_changed
      if current
        return unless change_allowed?(current, :registration_only, event.organization_id)
      else
        return unless writer_enabled?(:registration_only, event.organization_id)
      end
      if event.registration_only? && event.event_series_memberships.where.not(role: :registration).exists?
        @errors.add(:registration_only, "requires every series role to be Registration")
      end
      if !event.registration_only? && !event.event_series_memberships.registration.exists? &&
          event.ticket_types.where(kind: "registration").exists?
        @errors.add(:registration_only, "is required while this event has team-entry products")
      end
    end
    registration_series = event.event_series_memberships.registration.exists?
    doorless = if classification_changed
      event.registration_only? || registration_series
    else
      current&.registration_without_door?
    end
    validate_doorless(event) if doorless
  end

  def validate_type
    immutable(:first_stock_reserved_at)
    type = @record
    return unless type.will_save_change_to_kind? || type.registration_kind? ||
      (type.persisted? && type.will_save_change_to_event_id?)

    event = Event.lock("FOR NO KEY UPDATE").find_by(id: type.event_id)
    return unless event

    if type.persisted?
      current = TicketType.lock.find(type.id)
      if current.event_id != type.event_id && (current.registration_kind? || type.registration_kind?)
        @errors.add(:event, "cannot move a team-entry product to another event")
        return
      end
      if current.kind != type.kind
        return unless change_allowed?(current, :kind, event.organization_id)
      end
    elsif type.registration_kind?
      return unless writer_enabled?(:kind, event.organization_id)
    end
    return unless type.registration_kind?

    unless event.registration_event? && !event.event_series_memberships.where.not(role: :registration).exists?
      @errors.add(:kind, "requires a registration-only event or a Registration series role")
    end
    if type.pass? || type.admissions_per_night != 1 || type.ticket_type_included_events.exists?
      @errors.add(:kind, "cannot be a multi-night pass")
    end
    if type.door_allocation.to_i.positive? || type.event_seats.exists?
      @errors.add(:kind, "cannot have a door allocation or assigned seats")
    end
    validate_doorless(event) if type.will_save_change_to_kind?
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

    if RegistrationStockHistory.historical_reservation_at(record)
      @errors.add(field, "cannot change after stock has been reserved")
      return false
    end
    return true if RegistrationStockHistory.verified_unused?(record, cutoff: self.class.drained_at)

    @errors.add(field, "cannot change until prior stock history has been verified")
    false
  end

  def validate_doorless(event)
    @errors.add(:base, "Remove the doors-open time before configuring a registration event") if event.doors_open_at.present?
    @errors.add(:base, "Registration events cannot be included in a multi-night pass") if event.pass_inclusions.exists?
  end
end

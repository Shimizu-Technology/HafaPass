# frozen_string_literal: true

class InventoryAllocationManager
  class Invalid < StandardError; end

  def self.with_event_lock(event, ticket_type_ids)
    Passes::Locking.with_lock_retry do
      InventoryAllocation.transaction do
        event.organization.lock!("FOR KEY SHARE")
        events = Passes::Locking.lock_events_for_line_items!(event: event,
          line_items: ticket_type_ids.map { |id| { ticket_type_id: id } })
        yield events
      end
    end
  end

  def initialize(allocation)
    @allocation = allocation
    @event = allocation.event
  end

  def save!(attributes)
    self.class.with_event_lock(@event, [@allocation.ticket_type_id]) do |events|
      type = @allocation.ticket_type
      type.lock!
      @allocation.lock! if @allocation.persisted?
      @allocation.assign_attributes(attributes)
      require_unlinked!
      if @allocation.will_save_change_to_sales_location? && @allocation.sales_location.present? &&
          (location = @event.find_box_office_location(@allocation.sales_location))
        @allocation.sales_location = location.fetch("name")
      end
      @allocation.validate!
      delta = @allocation.quantity - (@allocation.quantity_in_database || 0)
      if @allocation.raw_remaining_quantity.negative?
        raise Invalid, "Quantity cannot be lower than the tickets already issued, released, or assigned."
      end
      if delta.positive?
        if @allocation.sales_location.present? && !@event.find_box_office_location(@allocation.sales_location)
          raise Invalid, "Select a current box office location before adding tickets to this hold."
        end
        raise Invalid, "Holds are available for general admission only." if type.event_seats.exists?

        at = Time.current
        bounded = EventCapacity.remaining_for_events(events.select { |event| event.id == @event.id || event.eligible_pass_night? }, at: at)
        if delta > type.checkout_available_quantity(at: at) || bounded.any? { |id, remaining| delta * (id == @event.id ? 1 : type.admissions_per_night) > remaining }
          raise Invalid, "There are not enough tickets available for this hold."
        end
      end
      @allocation.save!
    end
  end

  def release!(quantity: nil, due_at: nil)
    self.class.with_event_lock(@event, [@allocation.ticket_type_id]) do |events|
      @allocation.ticket_type.lock!
      @allocation.lock!
      if due_at && @allocation.sponsor_package_id
        next @allocation.sponsor_package_id
      end
      require_unlinked!
      if @allocation.roster_reserved?
        return if due_at

        raise Invalid, "Reserved participant roster holds cannot be released."
      end
      next if due_at && (!@allocation.auto_release_at || @allocation.auto_release_at > due_at)

      remaining = due_at ? @allocation.remaining_quantity(at: due_at) : @allocation.raw_remaining_quantity
      count = quantity.nil? ? remaining : Integer(quantity.to_s, exception: false)
      unless count && count >= 0 && count <= remaining && (quantity.nil? || count.positive?)
        raise Invalid, "Enter a release quantity within the tickets remaining in this hold."
      end
      next unless count.positive?

      @allocation.update!(released_quantity: @allocation.released_quantity + count)
      notify_waitlists_after_commit(events)
      nil
    end
  end

  def destroy!
    self.class.with_event_lock(@event, [@allocation.ticket_type_id]) do |events|
      @allocation.ticket_type.lock!
      @allocation.lock!
      require_unlinked!
      restores_inventory = @allocation.remaining_quantity.positive?
      unless @allocation.destroy
        raise Invalid, @allocation.errors.full_messages.to_sentence
      end

      notify_waitlists_after_commit(events) if restores_inventory
    end
  end

  private

  def require_unlinked!
    raise Invalid, InventoryAllocation::LINKED_WRITE_ERROR if @allocation.sponsor_package_id_in_database || @allocation.sponsor_package_id
  end

  def notify_waitlists_after_commit(events)
    ActiveRecord.after_all_transactions_commit do
      events.each(&:notify_waitlist_if_available)
    end
  end
end

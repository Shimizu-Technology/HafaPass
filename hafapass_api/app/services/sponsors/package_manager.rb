# frozen_string_literal: true

module Sponsors
  class PackageManager
    class Invalid < InventoryAllocationManager::Invalid; end
    class Forbidden < StandardError; end

    def self.linking_enabled?
      ENV["HAFAPASS_SPONSOR_PACKAGE_LINKING_ENABLED"] == "true"
    end

    def self.eligible_holds(package)
      pending_draws = InventoryAllocationDraw.joins(:inventory_hold)
        .merge(InventoryHold.active.where("inventory_holds.expires_at > ?", Time.current)).select(:inventory_allocation_id)
      InventoryAllocation.joins(:ticket_type)
        .where(ticket_types: { event_id: package.selling_events.select(:id) })
        .where(purpose: "sponsor", sales_location: nil, offline_reserved_quantity: 0, sponsor_package_id: nil,
          issued_quantity: 0, released_quantity: 0, corrected_quantity: 0)
        .where.not(id: Ticket.where.not(inventory_allocation_id: nil).select(:inventory_allocation_id))
        .where.not(id: GuestListEntry.where.not(inventory_allocation_id: nil).select(:inventory_allocation_id))
        .where.not(id: SponsorCompCorrection.select(:inventory_allocation_id))
        .where.not(ticket_type_id: EventSeat.where.not(ticket_type_id: nil).select(:ticket_type_id))
        .where.not(ticket_type_id: RosterEventConfiguration.select(:ticket_type_id))
        .where.not(id: RosterEventConfiguration.select(:bulk_inventory_allocation_id))
        .where.not(id: RosterEventConfiguration.select(:late_inventory_allocation_id))
        .where.not(id: pending_draws)
    end

    def self.release_due!(allocation_id, package_id:, due_at:)
      package = SponsorPackage.find(package_id)
      allocation = InventoryAllocation.find(allocation_id)
      new(package).release_due!(allocation, due_at: due_at)
    end

    def initialize(package, actor: nil)
      @package = package
      @actor = actor
    end

    def link!(allocation, per_type_cap: nil)
      mutate(candidate: allocation) do
        raise Invalid, "Sponsor hold linking is unavailable." unless self.class.linking_enabled?

        hold = @allocations.fetch(allocation.id)
        unless self.class.eligible_holds(@package).exists?(hold.id)
          raise Invalid, "Select an unlinked sponsor hold without a sales location, assigned seats, or outstanding checkout or offline draws."
        end
        if @package.lines.exists?(ticket_type_id: hold.ticket_type_id)
          raise Invalid, "This package already has a hold for that ticket type."
        end
        if @package.cutoff?
          raise Invalid, "Link stock while the package is draft or open with a future deadline."
        end

        @package.lines.create!(event_id: hold.ticket_type.event_id, ticket_type_id: hold.ticket_type_id,
          inventory_allocation: hold, per_type_cap: per_type_cap)
        hold.update!(sponsor_package: @package, auto_release_at: @package.claim_deadline_at)
        bump_sponsor_manifest_generations!
      end
    end

    def unlink!(allocation)
      mutate(candidate: allocation) do
        hold = linked_hold!(allocation.id)
        if @package.open? && @lines.one?
          raise Invalid, "Close the package before removing its last linked hold."
        end
        if reportable_history?(hold)
          raise Invalid, "Cannot unlink a hold that already has issued, assigned, released, or corrected sponsor activity."
        end
        if @package.cutoff? && hold.quantity > hold.issued_quantity + hold.released_quantity
          raise Invalid, "Finish releasing or redeeming the reserved stock before unlinking this hold."
        end

        @lines.fetch(hold.id).destroy!
        hold.update!(sponsor_package: nil, auto_release_at: nil)
        bump_sponsor_manifest_generations!
      end
    end

    def open!
      mutate do
        raise Invalid, "This package is already open." if @package.open?
        raise Invalid, "Link at least one hold before opening this package." if @lines.empty?
        if @package.claim_deadline_at <= Time.current
          raise Invalid, "Set a future deadline before opening this package."
        end
        if @package.closed? && @allocations.values.none? { |hold| hold.quantity > hold.issued_quantity + hold.released_quantity }
          raise Invalid, "There is no unreleased stock available to reopen."
        end

        @package.update!(state: :open, closed_at: nil)
      end
    end

    def close!
      mutate do
        raise Invalid, "Only an open package can be closed." unless @package.open?

        @package.update!(state: :closed, closed_at: Time.current)
        ClaimLinkManager.sync_close!(@package)
      end
    end

    def extend!(deadline)
      mutate do
        if !deadline || deadline <= [Time.current, @package.claim_deadline_at].max
          raise Invalid, "Choose a future deadline later than the current deadline."
        end

        # The new deadline gets its own 24-hour reminder (Sponsors::DeadlineReminders).
        @package.update!(claim_deadline_at: deadline, reminder_24h_sent_at: nil)
        @allocations.each_value { |hold| hold.update!(auto_release_at: deadline) }
        ClaimLinkManager.sync_deadline!(@package, @package.sponsor_claim_links.active.first)
      end
    end

    def release!(allocation, quantity: nil)
      mutate(candidate: allocation) do
        hold = linked_hold!(allocation.id)
        remaining = hold.remaining_quantity
        count = quantity.nil? ? remaining : Integer(quantity.to_s, exception: false)
        unless count && count.between?(1, remaining)
          raise Invalid, "Enter a release quantity within the unassigned stock in this hold."
        end

        release_stock!(hold, count)
      end
    end

    def release_due!(allocation, due_at:)
      with_context(candidate: allocation) do
        next if @package.claim_deadline_at > due_at || !@lines.key?(allocation.id)

        hold = linked_hold!(allocation.id)
        count = hold.remaining_quantity
        release_stock!(hold, count) if count.positive?
      end
    end

    def read_stock
      with_context(candidate: nil) do
        authorize_inventory!
        yield @lines.values, @allocations
      end
    end

    def assign!(allocation, attributes)
      mutate(candidate: allocation) do
        hold = linked_hold!(allocation.id)
        entry = hold.guest_list_entries.build(assignment_attributes(attributes).merge(event_id: hold.ticket_type.event_id,
          ticket_type_id: hold.ticket_type_id, added_by: @actor.email))
        save_assignment!(entry, hold, previous_quantity: 0)
        entry
      end
    end

    def update_assignment!(entry, allocation, attributes)
      mutate(candidate: allocation, entry: entry) do
        hold = unredeemed_assignment!(entry, allocation.id)
        previous_quantity = entry.quantity
        entry.assign_attributes(assignment_attributes(attributes))
        save_assignment!(entry, hold, previous_quantity: previous_quantity)
      end
    end

    def cancel_assignment!(entry, allocation)
      mutate(candidate: allocation, entry: entry) do
        hold = unredeemed_assignment!(entry, allocation.id)
        entry.destroy!
        release_stock!(hold, entry.quantity) if @package.cutoff?
      end
    end

    # Checkout already owns its attempt and organization locks. This method
    # acquires the remainder of the prefix in the same checkout transaction.
    def lock_redemption!(allocation, entry)
      events = lock_context!(candidate: allocation, entry: entry) { yield }
      if @allocations.fetch(allocation.id).sponsor_package_id != @package.id
        raise Passes::Locking::LockSetChanged, "Sponsor package link changed before redemption"
      end
      unredeemed_assignment!(entry, allocation.id)
      authorize!(:manage_attendees, event: @events.fetch(entry.event_id))
      events
    end

    # Named comp issuance (Sponsors::CompIssuer). The checkout attempt comes
    # first, then the common prefix: organization FOR KEY SHARE → selling and
    # pass events → ticket types → allocations → package. The issuer locks
    # tiers next and issues every order inside this transaction.
    def lock_comp_issuance!(attempt, lease_token, allocation_ids)
      Passes::Locking.with_lock_retry do
        SponsorPackage.transaction do
          attempt.lock!
          attempt.verify_owner!(lease_token)
          @package.organization.lock!("FOR KEY SHARE")
          lock_context!(candidate: nil, entry: nil)
          authorize_inventory!
          holds = allocation_ids.map { |id| linked_hold!(id) }
          holds.each { |hold| authorize!(:manage_attendees, event: @events.fetch(@types.fetch(hold.ticket_type_id).event_id)) }
          raise Invalid, "This package is closed to new comps." unless @package.accepts_assignments?

          yield @events, @types, holds.index_by(&:id)
        end
      end
    end

    # Claim issuance (Sponsors::ClaimService). The caller already holds the
    # claim row and organization FOR KEY SHARE. This acquires the remainder of
    # the prefix: selling and pass events → ticket types → allocations →
    # package. When allocation_ids is nil, returns [events, types, allocations,
    # lines] so the caller can lock the claim link and recheck credentials
    # before classifying missing-hold refusals.
    def lock_context_for_claim!(allocation_ids = nil)
      lock_context!(candidate: nil, entry: nil)
      return [@events, @types, @allocations, @lines] if allocation_ids.nil?

      holds = allocation_ids.map { |id| linked_hold!(id) }
      [@events, @types, holds.index_by(&:id)]
    end

    # Same-slot correction (Sponsors::CorrectComp). Attempt first, then
    # organization FOR NO KEY UPDATE → selling and pass events by ID →
    # original order → root ticket + all children by ID → ticket type →
    # allocation FOR NO KEY UPDATE → package FOR NO KEY UPDATE → tiers FOR SHARE.
    def lock_correction!(ticket, attempt, lease_token)
      Passes::Locking.with_lock_retry do
        SponsorPackage.transaction do
          attempt.lock!
          attempt.verify_owner!(lease_token)
          @package.organization.lock!("FOR NO KEY UPDATE")

          order = ticket.order
          allocation = ticket.inventory_allocation
          raise Invalid, "Select an active sponsor comp ticket from this hold." unless allocation

          pass_night_ids = Array(ticket.pass_night_event_ids)
          child_night_ids = ticket.child_tickets.distinct.pluck(:event_id)
          type_night_ids = TicketTypeIncludedEvent.where(ticket_type_id: allocation.ticket_type_id).pluck(:included_event_id)
          all_event_ids = ([order.event_id] + pass_night_ids + child_night_ids + type_night_ids).uniq.sort
          events = Event.where(id: all_event_ids).order(:id).lock("FOR NO KEY UPDATE").to_a
          locked_event_ids = events.map(&:id)
          current_pass_night_ids = Array(Ticket.where(id: ticket.id).pick(:pass_night_event_ids))
          current_child_night_ids = ticket.child_tickets.distinct.pluck(:event_id)
          current_type_night_ids = TicketTypeIncludedEvent.where(ticket_type_id: allocation.ticket_type_id).pluck(:included_event_id)
          if ((current_pass_night_ids + current_child_night_ids + current_type_night_ids) - locked_event_ids).any?
            raise Passes::Locking::LockSetChanged, "Pass night set changed while acquiring event locks"
          end

          order.lock!

          root = ticket.lock!
          children = root.child_tickets.order(:id).lock.to_a

          type = TicketType.lock.find(allocation.ticket_type_id)
          hold = InventoryAllocation.lock("FOR NO KEY UPDATE").find(allocation.id)
          raise Invalid, "This hold is not linked to the package." unless hold.sponsor_package_id == @package.id

          @package.lock!("FOR NO KEY UPDATE")

          tiers = lock_active_tiers!([type])

          @events = events.index_by(&:id)
          @types = { type.id => type }
          @allocations = { hold.id => hold }
          @lines = @package.lines.index_by(&:inventory_allocation_id)

          authorize_inventory!
          authorize!(:manage_attendees, event: @events.fetch(type.event_id))

          yield @events, @types, hold, tiers, root, children
        end
      end
    end

    private

    def lock_active_tiers!(ticket_types)
      locked = PricingTier.where(ticket_type_id: ticket_types.map(&:id)).order(:id).lock("FOR SHARE").to_a
      by_type = locked.group_by(&:ticket_type_id)
      at = Time.current
      ticket_types.to_h do |type|
        tiers = by_type.fetch(type.id, []).sort_by { |tier| [tier.position, tier.id] }
        [type.id, tiers.find { |tier| tier.active?(at: at) }]
      end
    end

    def mutate(candidate: nil, entry: nil)
      with_context(candidate: candidate, entry: entry) do
        authorize_inventory!
        authorize!(:manage_attendees, event: @events.fetch(candidate.ticket_type.event_id)) if entry
        yield
      end
    end

    def with_context(candidate:, entry: nil)
      Passes::Locking.with_lock_retry do
        SponsorPackage.transaction do
          @package.organization.lock!("FOR KEY SHARE")
          lock_context!(candidate: candidate, entry: entry)
          yield
        end
      end
    end

    def lock_context!(candidate:, entry:)
      before = composition(candidate)
      events = Passes::Locking.lock_events!(Event.where(id: before.fetch(:events)).to_a)
      entry&.lock!
      yield if block_given?
      @events = events.index_by(&:id)
      @types = TicketType.where(id: before.fetch(:types)).order(:id).lock.index_by(&:id)
      @allocations = InventoryAllocation.where(id: before.fetch(:allocations)).order(:id)
        .lock("FOR NO KEY UPDATE").index_by(&:id)
      @package.lock!("FOR NO KEY UPDATE")
      raise ActiveRecord::RecordNotFound if candidate && !@allocations.key?(candidate.id)

      # Another event may have been linked while acquiring this prefix.
      if composition(candidate) != before
        raise Passes::Locking::LockSetChanged, "Sponsor package composition changed while acquiring locks"
      end

      @lines = @package.lines.index_by(&:inventory_allocation_id)
      unless @lines.values.all? { |line| coherent?(line) }
        raise Invalid, "The sponsor package contains a hold outside its selling scope."
      end
      events
    end

    def composition(candidate)
      links = @package.lines.reorder(:id).pluck(:id, :event_id, :ticket_type_id, :inventory_allocation_id)
      candidate_type = TicketType.find(candidate.ticket_type_id) if candidate
      if candidate_type && candidate_type.event.organization_id != @package.organization_id
        raise Invalid, "The hold must belong to a selling event in this package."
      end
      types = (links.map { |link| link[2] } + [candidate_type&.id]).compact.uniq.sort
      pass_events = TicketTypeIncludedEvent.where(ticket_type_id: types).distinct.pluck(:included_event_id)
      {
        links: links,
        events: (links.map { |link| link[1] } + pass_events + [@package.event_id, candidate_type&.event_id]).compact.uniq.sort,
        types: types,
        allocations: (links.map { |link| link[3] } + [candidate&.id]).compact.uniq.sort
      }
    end

    def coherent?(line)
      hold = @allocations[line.inventory_allocation_id]
      hold && hold.sponsor_package_id == @package.id && hold.ticket_type_id == line.ticket_type_id &&
        @types[line.ticket_type_id]&.event_id == line.event_id && in_selling_scope?(line.event_id)
    end

    def in_selling_scope?(event_id)
      @events[event_id]&.organization_id == @package.organization_id && @package.selling_events.exists?(id: event_id)
    end

    def linked_hold!(id)
      raise Invalid, "This hold is not linked to the package." unless @lines.key?(id)

      @allocations.fetch(id)
    end

    def reportable_history?(hold)
      hold.issued_quantity.positive? ||
        hold.released_quantity.positive? ||
        hold.corrected_quantity.positive? ||
        hold.tickets.exists? ||
        hold.guest_list_entries.exists? ||
        SponsorCompCorrection.where(inventory_allocation_id: hold.id).exists?
    end

    def authorize_inventory!
      authorize!(:manage_inventory)
      @events.each_value { |event| authorize!(:manage_inventory, event: event) }
    end

    def authorize!(permission, event: nil)
      return if @actor && OrganizationAuthorization.allowed?(user: @actor, organization: @package.organization,
        permission: permission, event: event)

      raise Forbidden, "You do not have permission to manage this sponsor package."
    end

    def unredeemed_assignment!(entry, allocation_id)
      hold = linked_hold!(allocation_id)
      if entry.redeemed? || entry.inventory_allocation_id != hold.id || entry.ticket_type_id != hold.ticket_type_id ||
          entry.event_id != hold.ticket_type.event_id
        raise Invalid, "Select an unredeemed assignment belonging to this hold."
      end

      hold
    end

    def assignment_attributes(attributes)
      attributes = attributes.symbolize_keys.slice(:guest_name, :guest_email, :guest_phone, :notes, :quantity)
      return attributes unless attributes.key?(:quantity)

      quantity = Integer(attributes[:quantity].to_s, exception: false)
      raise Invalid, "Enter a whole number of tickets between 1 and 10." unless quantity&.between?(1, 10)

      attributes.merge(quantity: quantity)
    end

    def save_assignment!(entry, hold, previous_quantity:)
      authorize!(:manage_attendees, event: @events.fetch(entry.event_id))
      entry.validate!
      increase = entry.quantity - previous_quantity
      at = Time.current
      if increase.positive?
        raise Invalid, "This package is closed to new assignments." unless @package.accepts_assignments?(at: at)
        if increase > hold.remaining_quantity(at: at)
          raise Invalid, "There are not enough unassigned tickets in this hold."
        end
      end
      entry.save!
      release_stock!(hold, -increase) if increase.negative? && @package.cutoff?(at: at)
    end

    def release_stock!(hold, count)
      hold.update!(released_quantity: hold.released_quantity + count)
      event = @events.fetch(hold.ticket_type.event_id)
      included = @types.fetch(hold.ticket_type_id).included_events.map { |night| @events.fetch(night.id) }
      ActiveRecord.after_all_transactions_commit do
        [event, *included].uniq(&:id).each(&:notify_waitlist_if_available)
      end
    end

    # Atomically invalidate cached manifests for every event whose scanner
    # tickets now carry (or no longer carry) a sponsor_comp_label. @events is
    # the full locked set for this transaction (direct-ticket events + pass-child
    # events), already sorted by event_id per LOCKING.md ordering.
    def bump_sponsor_manifest_generations!
      Event.where(id: @events.keys).order(:id)
        .update_all("admission_manifest_generation = admission_manifest_generation + 1")
    end
  end
end

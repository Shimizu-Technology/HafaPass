# frozen_string_literal: true

module Seating
  class HoldAllocator
    HOLD_DURATION = 10.minutes

    class HoldError < StandardError; end
    Result = Data.define(:session, :token)

    def self.call(**)
      new(**).call
    end

    # unlocked_ticket_type_ids: the hidden ticket types the buyer's access code
    # unlocks. Public checkout cannot hold a hidden type's seat without one.
    def initialize(event:, event_seat_ids:, accessibility_attested:, user: nil, source: "online", at: Time.current,
      public_checkout: false, waiting_room_token: nil, unlocked_ticket_type_ids: [])
      @event = event
      @event_seat_ids = Array(event_seat_ids).map(&:to_i).uniq.sort
      @accessibility_attested = ActiveModel::Type::Boolean.new.cast(accessibility_attested) || false
      @user = user
      @source = source
      @at = at
      @public_checkout = public_checkout
      @waiting_room_token = waiting_room_token
      @unlocked_ticket_type_ids = unlocked_ticket_type_ids
    end

    def call
      waiting_room_required = @public_checkout && CheckoutWaitingRooms::Admission.required?(event)
      if waiting_room_required
        CheckoutWaitingRooms::Admission.preflight!(event: event, token: @waiting_room_token)
      end
      raise HoldError, "Select at least one seat" if event_seat_ids.empty?
      raise HoldError, "This event is not currently on sale" unless event.sales_open?(at: at)
      unless event.event_seating_configuration&.status_active?
        raise HoldError, "Assigned seating is not active for this event"
      end

      result = nil
      SeatHoldSession.transaction do
        if waiting_room_required
          Commerce::CheckoutLock.with_timeout do
            event.organization.lock!("FOR KEY SHARE")
            event.lock!("FOR NO KEY UPDATE")
            CheckoutWaitingRooms::Admission.check!(event: event, token: @waiting_room_token)
          end
        end

        # Share at least one type lock with every stock writer on a seated
        # event, including general admission sales from other ticket types.
        types = event.ticket_types.order(:id).lock("FOR NO KEY UPDATE").index_by(&:id)
        configuration = EventSeatingConfiguration.lock_for_events!(event.id).first
        raise HoldError, "Assigned seating is not active for this event" unless configuration&.status_active?
        # New and reparented types serialize on the configuration. Retry if the
        # set changed before we acquired it, without a late ticket type lock.
        if (event.ticket_types.ids - types.keys).any?
          raise Commerce::CheckoutLock::Busy, Commerce::CheckoutLock::MESSAGE
        end
        event.reload
        if @public_checkout && !waiting_room_required && CheckoutWaitingRooms::Admission.required?(event)
          raise CheckoutWaitingRooms::Admission::Required
        end
        raise HoldError, "This event is not currently on sale" unless event.sales_open?(at: at)

        selected = configuration.event_seats.where(id: event_seat_ids)
        seats = selected.includes(venue_seat: { seating_row: :seating_section }).order(:id).lock.to_a
        unless seats.length == event_seat_ids.length && seats.all? { |seat| types.key?(seat.ticket_type_id) }
          raise HoldError, "One or more seats are not part of this event"
        end
        # Same answer as a seat that does not exist, so holds cannot probe hidden types.
        raise HoldError, "One or more seats are not part of this event" if seats.any? { |seat| locked?(types.fetch(seat.ticket_type_id)) }
        unless seats.all? { |seat| types.fetch(seat.ticket_type_id).on_sale?(at: at) }
          raise HoldError, "One or more selected seats are not on sale right now"
        end

        Commerce::CheckoutLock.with_timeout do
          SessionLifecycle.expire_stale!(event_seat_ids: event_seat_ids, at: at)
        end
        unavailable = seats.reject { |seat| selectable_after_lock?(seat) }
        raise HoldError, "One or more selected seats are no longer available" if unavailable.any?

        quantities = seats.map(&:ticket_type_id).tally
        if event.remaining_capacity(at: at) < seats.size ||
            quantities.any? { |id, quantity| types.fetch(id).checkout_available_quantity(at: at) < quantity }
          raise HoldError, "One or more selected seats are no longer available"
        end

        validate_accessibility!(seats)
        token, digest = Credential.issue
        session = configuration.seat_hold_sessions.create!(
          user: user,
          token_digest: digest,
          source: source,
          accessibility_attested: accessibility_attested,
          expires_at: at + HOLD_DURATION
        )
        seats.each do |seat|
          tier = types.fetch(seat.ticket_type_id).active_pricing_tier(at: at)
          session.seat_holds.create!(
            event_seat: seat,
            pricing_tier: tier,
            unit_price_cents: tier&.price_cents || types.fetch(seat.ticket_type_id).price_cents
          )
        end
        # For a bearer hold, the required audit is the durable event-side
        # evidence. Updating the event row here would invert the lock order.
        RegistrationStockHistory.stamp!(events: waiting_room_required ? [event] : [],
          types: types.values_at(*quantities.keys), at: session.created_at)
        Commerce::CheckoutLock.with_timeout do
          Audit.record!(event: event, action: "seat_hold.created", session: session, actor: user,
            metadata: { source: source, event_seat_ids: event_seat_ids })
        end
        result = Result.new(session: session, token: token)
      end
      result
    rescue ActiveRecord::RecordNotUnique
      raise HoldError, "One or more selected seats are no longer available"
    end

    private

    attr_reader :event, :event_seat_ids, :accessibility_attested, :user, :source, :at

    def locked?(ticket_type)
      @public_checkout && ticket_type.hidden? && !@unlocked_ticket_type_ids.include?(ticket_type.id)
    end

    def selectable_after_lock?(seat)
      seat.operational_status_available? &&
        !Ticket.where(event_seat: seat, status: [:issued, :checked_in, :transferred]).exists? &&
        !SeatHold.where(event_seat: seat, status: [:active, :claimed]).joins(:seat_hold_session)
          .where("seat_hold_sessions.expires_at > ?", at).exists?
    end

    def validate_accessibility!(seats)
      protected_seats = seats.select { |seat| seat.accessible_inventory? && !seat.generally_released?(at: at) }
      return if protected_seats.empty?
      raise HoldError, "Confirm that accessible seating is needed for this party" unless accessibility_attested

      protected_companions = protected_seats.select { |seat| seat.venue_seat.accessibility_kind_companion? }
      wheelchair_groups = seats.select { |seat| seat.venue_seat.accessibility_kind_wheelchair? }
        .map(&:companion_group).compact
      unless protected_companions.all? { |seat| wheelchair_groups.include?(seat.companion_group) }
        raise HoldError, "Companion seats must be selected with their wheelchair location"
      end

      protected_companions.group_by(&:companion_group).each_value do |companions|
        raise HoldError, "A wheelchair location may include at most three companion seats" if companions.length > 3
      end
    end
  end
end

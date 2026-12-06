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

      result = nil
      SeatHoldSession.transaction do
        Commerce::CheckoutLock.with_timeout do
          event.organization.lock!("FOR KEY SHARE")
          event.lock!("FOR NO KEY UPDATE")
          CheckoutWaitingRooms::Admission.check!(event: event, token: @waiting_room_token) if waiting_room_required
        end
        raise HoldError, "This event is not currently on sale" unless event.sales_open?(at: at)

        configuration = event.event_seating_configuration
        raise HoldError, "Assigned seating is not active for this event" unless configuration&.status_active?

        selected = configuration.event_seats.where(id: event_seat_ids)
        types = event.ticket_types.where(id: selected.select(:ticket_type_id)).order(:id).lock.index_by(&:id)
        configuration.lock!
        seats = selected.includes(venue_seat: { seating_row: :seating_section }).order(:id).lock.to_a
        raise HoldError, "One or more seats are not part of this event" unless seats.length == event_seat_ids.length
        # Same answer as a seat that does not exist, so holds cannot probe hidden types.
        raise HoldError, "One or more seats are not part of this event" if seats.any? { |seat| locked?(types.fetch(seat.ticket_type_id)) }
        unless types.values.all? { |type| type.on_sale?(at: at) }
          raise HoldError, "One or more selected seats are not on sale right now"
        end

        SessionLifecycle.expire_stale!(event_seat_ids: event_seat_ids, at: at)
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
        RegistrationStockHistory.stamp!(events: [event], types: types.values, at: session.created_at)
        Audit.record!(event: event, action: "seat_hold.created", session: session, actor: user,
          metadata: { source: source, event_seat_ids: event_seat_ids })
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

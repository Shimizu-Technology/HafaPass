# frozen_string_literal: true

module WaitlistOffers
  class Issuer
    OFFER_DURATION = 30.minutes

    class OfferError < StandardError; end

    def self.call(entry:, ticket_type: nil)
      new(entry: entry, ticket_type: ticket_type).call
    end

    def initialize(entry:, ticket_type: nil)
      @entry = entry
      @ticket_type = ticket_type
    end

    def call
      offer = nil
      Passes::Locking.with_lock_retry do
        Event.transaction do
          # docs/LOCKING.md: organization precedes event and waitlist locks.
          entry.event.organization.lock!
          types = ticket_type || entry.ticket_type
          candidates = types ? [types.id] : entry.event.ticket_types.ids
          locked_events = Passes::Locking.lock_events_for_line_items!(event: entry.event,
            line_items: candidates.map { |id| { ticket_type_id: id } })
          WaitlistLocks.with(entry: entry) do
            raise OfferError, "Only waiting entries can receive an offer" unless entry.waiting?
            at = Time.current
            # Covers policy holds and suspended or closed sales: an offer reserves
            # inventory and emails the buyer, so it must not go out while nobody can buy.
            raise OfferError, "This event is not currently on sale" unless entry.event.sales_open?(at: at)
            WaitlistDelivery.ensure_address!(entry.event)

            events_by_id = locked_events.index_by(&:id)
            selected = select_ticket_type(at: at, events_by_id: events_by_id)
            selected.lock!
            if !candidates.include?(selected.id)
              raise Passes::Locking::LockSetChanged, "Waitlist ticket types changed while acquiring event locks"
            end
            unless selected.on_sale?(at: at)
              raise OfferError, "#{selected.name} is not currently on sale"
            end
            if Commerce::PublicPassAvailability.blocked_type_ids(event: entry.event, ticket_types: [selected],
                events_by_id: events_by_id).any?
              raise OfferError, Commerce::PublicPassAvailability::MESSAGE
            end
            if selected.roster_reserved?
              raise OfferError, "#{selected.name} is reserved for participant roster issuance"
            end
            night_ids = selected.ticket_type_included_events.pluck(:included_event_id)
            nights = locked_events.select { |night| night_ids.include?(night.id) && night.eligible_pass_night? }
            raise OfferError, "All included nights for this pass have been cancelled" if selected.pass? && nights.empty?

            remaining = EventCapacity.remaining_for_events([entry.event, *nights], at: at)
            available_passes = remaining.map { |id, seats| id == entry.event.id ? seats : seats / selected.admissions_per_night }
            quantity = [entry.quantity, selected.checkout_available_quantity(at: at), *available_passes].min
            raise OfferError, "No inventory is available for this waitlist entry" unless quantity.positive?

            tier = selected.active_pricing_tier(at: at)
            tier&.lock!
            offer = entry.waitlist_offers.create!(
              event: entry.event,
              ticket_type: selected,
              pricing_tier: tier,
              quantity: quantity,
              unit_price_cents: tier&.price_cents || selected.price_cents,
              expires_at: OFFER_DURATION.from_now
            )
            entry.update!(status: :offered, notified_at: Time.current, expires_at: offer.expires_at, delivery_failure: nil)
            EmailService.send_waitlist_offer_async(offer)
          end
        end
      end
      offer
    rescue WaitlistDelivery::AddressMissing => e
      raise OfferError, e.message
    rescue ActiveRecord::RecordNotUnique
      raise OfferError, "This waitlist entry already has an active offer"
    end

    private

    attr_reader :entry, :ticket_type

    def select_ticket_type(at:, events_by_id:)
      explicit = ticket_type || entry.ticket_type
      if explicit
        unless explicit.event_id == entry.event_id
          raise OfferError, "Ticket type is not available for this waitlist entry"
        end
        unless explicit.on_sale?(at: at)
          raise OfferError, "#{explicit.name} is not currently on sale"
        end
        return explicit
      end

      # An offer is a purchase right, so a hidden type is offered only when staff pick it.
      candidates = entry.event.ticket_types.publicly_listed.order(:id).select { |candidate| candidate.available_quantity.positive? }
      raise OfferError, "No inventory is available for this waitlist entry" if candidates.empty?

      on_sale = candidates.select { |candidate| candidate.on_sale?(at: at) }
      ActiveRecord::Associations::Preloader.new(records: on_sale.select(&:pass?), associations: :ticket_type_included_events).call
      blocked_ids = Commerce::PublicPassAvailability.blocked_type_ids(event: entry.event, ticket_types: on_sale,
        events_by_id: events_by_id)
      selected = on_sale.find { |candidate| !blocked_ids.include?(candidate.id) }
      raise OfferError, "No ticket types with available inventory are currently on sale" unless selected

      selected
    end
  end
end

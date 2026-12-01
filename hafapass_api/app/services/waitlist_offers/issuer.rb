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
      Event.transaction do
        # docs/LOCKING.md: organization precedes event and waitlist locks.
        entry.event.organization.lock!
        entry.event.lock!
        WaitlistLocks.with(entry: entry) do
          raise OfferError, "Only waiting entries can receive an offer" unless entry.waiting?
          at = Time.current
          # Covers policy holds and suspended or closed sales: an offer reserves
          # inventory and emails the buyer, so it must not go out while nobody can buy.
          raise OfferError, "This event is not currently on sale" unless entry.event.sales_open?(at: at)
          WaitlistDelivery.ensure_address!(entry.event)

          selected = select_ticket_type(at: at)
          selected.lock!
          unless selected.on_sale?(at: at)
            raise OfferError, "#{selected.name} is not currently on sale"
          end
          quantity = [entry.quantity, selected.available_quantity, entry.event.remaining_capacity].min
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
      offer
    rescue WaitlistDelivery::AddressMissing => e
      raise OfferError, e.message
    rescue ActiveRecord::RecordNotUnique
      raise OfferError, "This waitlist entry already has an active offer"
    end

    private

    attr_reader :entry, :ticket_type

    def select_ticket_type(at: Time.current)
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

      selected = candidates.find { |candidate| candidate.on_sale?(at: at) }
      raise OfferError, "No ticket types with available inventory are currently on sale" unless selected

      selected
    end
  end
end

# frozen_string_literal: true

module Marketplace
  class EventSerializer
    def self.call(event, purchasable: nil, fee_terms: nil, locale: AppLocale::DEFAULT)
      new(event, purchasable: purchasable, fee_terms: fee_terms, locale: locale).call
    end

    def self.for_events(events, fee_terms:, locale:, check_capacity: false)
      at = Time.current
      allocations = EventCapacity.direct_allocations_by_type(events.map(&:id), at: at)
      pass_types = events.flat_map { |event| event.ticket_types.select { |type| type.pass? && type.publicly_listed? } }
      ActiveRecord::Associations::Preloader.new(records: pass_types,
        associations: { ticket_type_included_events: { included_event: :organizer_profile } }).call
      events.to_h do |event|
        [event.id, new(event, purchasable: check_capacity ? nil : event.organizer_sales_verified?, fee_terms: fee_terms,
          locale: locale, allocations: allocations, at: at).call]
      end
    end

    def initialize(event, purchasable:, fee_terms: nil, locale: AppLocale::DEFAULT, allocations: nil, at: Time.current)
      @event = event
      @locale = locale
      @purchasable = purchasable
      @fee_terms = fee_terms
      @allocations = allocations
      @at = at
    end

    def call
      content = event.content_for(@locale)
      types = ordered_ticket_types.to_a
      blocked_ids = Commerce::PublicPassAvailability.blocked_type_ids(event: event, ticket_types: types)
      tickets = types.map { |type| ticket_type_json(type, sale_paused: blocked_ids.include?(type.id)) }
      can_purchase = purchasable.nil? ? event.sales_open?(at: @at) && event.has_available_inventory?(at: @at) : purchasable
      if blocked_ids.any?
        can_purchase &&= tickets.any? { |ticket| ticket[:on_sale] && ticket[:quantity_remaining].positive? }
      end
      {
        id: event.id,
        title: content[:title],
        slug: event.slug,
        short_description: content[:short_description],
        content_locale: content[:locale],
        machine_translated: content[:machine_translated],
        original_content: content[:locale] == AppLocale::DEFAULT ? nil : event.slice(*Event::CONTENT_FIELDS),
        cover_image_url: event.cover_image_url,
        page_customization: event.page_customization.is_a?(Hash) ?
          event.page_customization.slice("focal_point", "accent") : {},
        image_asset_host: S3Service.public_asset_host,
        starts_at: event.starts_at,
        ends_at: event.ends_at,
        timezone: event.timezone,
        category: event.category,
        category_label: event.category_label,
        venue_name: event.venue_name,
        venue_city: event.venue_city,
        venue: event.venue && { name: event.venue.name, slug: event.venue.slug, village: event.venue.village },
        organizer: {
          name: event.organizer_profile.business_name,
          slug: event.organization.slug,
          verified: event.organizer_profile.verification_status_verified?
        },
        ticket_types: tickets,
        purchasable: can_purchase
      }
    end

    private

    attr_reader :event, :purchasable

    def fee_terms
      @fee_terms ||= Commerce::ServiceFee.terms
    end

    # Hidden and switched-off ticket types never appear on public cards.
    def ordered_ticket_types
      if event.ticket_types.loaded?
        return event.ticket_types.select(&:publicly_listed?).sort_by { |type| [type.sort_order || 0, type.id] }
      end

      event.ticket_types.publicly_listed.order(:sort_order, :id)
    end

    def ticket_type_json(type, sale_paused:)
      content = type.content_for(@locale)
      current_price_cents = type.current_price_cents
      fee = Commerce::ServiceFee.for_event(event, current_price_cents, terms: fee_terms)
      payload = {
        id: type.id,
        name: content[:name],
        description: content[:description],
        machine_translated: content[:machine_translated],
        original_name: type.name,
        original_description: type.description,
        current_price_cents: current_price_cents,
        all_in_price_cents: fee.all_in_price_cents,
        service_fee_cents: fee.buyer_fee_cents,
        price_cents: type.price_cents,
        quantity_remaining: type.available_quantity(at: @at, allocated_quantity: @allocations&.fetch(type.id, 0)),
        on_sale: !sale_paused && event.sales_open?(at: @at) && type.on_sale?(at: @at)
      }
      payload[:sale_unavailable_reason] = Commerce::PublicPassAvailability::CODE if sale_paused
      payload
    end
  end
end

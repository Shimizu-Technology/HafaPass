# frozen_string_literal: true

class Api::V1::VenuesController < ApplicationController
  include Paginatable
  skip_before_action :authenticate_user!

  def index
    venues = Venue.published.joins(:events).merge(Event.discoverable).distinct.order(:name)
    venues = venues.accent_insensitive_equals(:village, params[:village]) if params[:village].present?
    pagy, records = paginate(venues)
    render json: { venues: records.map { |venue| venue_json(venue) }, meta: pagination_meta(pagy) }
  end

  def show
    venue = Venue.find_by_public_slug!(params[:slug], scope: Venue.published)
    events = venue.events.merge(Event.discoverable).includes(:venue, :organization, :organizer_profile,
      ticket_types: [:inventory_holds, :waitlist_offers,
        { event_seats: :active_precheckout_seat_holds },
        { pricing_tiers: [:inventory_holds, :waitlist_offers, :active_precheckout_seat_holds] }]).order(:starts_at)
    pagy, records = paginate(events)
    json = venue_json(venue).merge(
      events: Marketplace::EventSerializer.for_events(records, fee_terms: listing_fee_terms, locale: request_locale).values,
      meta: pagination_meta(pagy)
    )
    # A retired link name still finds the venue; the SPA swaps in `slug`.
    json[:redirected_from] = params[:slug] if venue.slug != params[:slug]
    render json: json
  end

  private

  def venue_json(venue)
    venue.as_json(only: [:id, :name, :slug, :address, :village, :description, :website_url,
      :accessibility_notes, :verified]).merge(
      "latitude" => venue.latitude&.to_f,
      "longitude" => venue.longitude&.to_f
    )
  end
end

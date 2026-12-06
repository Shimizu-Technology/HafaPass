# frozen_string_literal: true

require "bigdecimal"
require "erb"

module VenueDirections
  NON_PHYSICAL_VENUE_PATTERN = /\A(?:online|virtual|remote|livestream|live\s+stream|zoom|tba|tbd|to\s+be\s+announced|secret\s+location)\z/i

  module_function

  def available?(event)
    return false unless event
    return false if hidden_or_online?(event)
    return true if event.respond_to?(:has_coordinates?) && event.has_coordinates?

    address = event.venue_address.to_s.strip
    city = event.venue_city.to_s.strip
    name = event.venue_name.to_s.strip

    return true if address.present? || city.present?
    return false if name.blank? || NON_PHYSICAL_VENUE_PATTERN.match?(name)

    true
  end

  def coordinates_available?(event)
    available?(event) && event.respond_to?(:has_coordinates?) && event.has_coordinates?
  end

  def hidden_or_online?(event)
    return true if event.respond_to?(:venue_hidden?) && event.venue_hidden?
    return true if event.respond_to?(:online?) && event.online?
    return true if event.respond_to?(:is_online?) && event.is_online?

    false
  end

  def format_coord(value)
    return nil if value.blank?

    decimal = BigDecimal(value.to_s).round(6)
    decimal = BigDecimal("0") if decimal.zero?
    decimal.to_s("F").sub(/\.0+\z/, "").sub(/(\.\d*?[1-9])0+\z/, '\1')
  rescue ArgumentError
    nil
  end

  def formatted_coordinates(latitude, longitude)
    lat = format_coord(latitude)
    lng = format_coord(longitude)
    return nil if lat.blank? || lng.blank?

    "#{lat},#{lng}"
  end

  def destination_query(event)
    name = event.venue_name.to_s.strip
    address = event.venue_address.to_s.strip
    city = event.venue_city.to_s.strip
    city = "" if city.present? && address.downcase.include?(city.downcase)

    [name, address, city].reject(&:blank?).join(", ")
  end

  # Simplest universal target for email and PDF links: opens Google Maps
  # directions directly on iOS, Android, and desktop without any redirect hop.
  def google_maps_url(event)
    return nil unless available?(event)

    destination = if coordinates_available?(event)
      formatted_coordinates(event.effective_latitude, event.effective_longitude)
    else
      query = destination_query(event)
      return nil if query.blank?

      ERB::Util.url_encode(query)
    end

    "https://www.google.com/maps/dir/?api=1&destination=#{destination}"
  end

  def google_maps_check_url(latitude, longitude)
    coords = formatted_coordinates(latitude, longitude)
    return nil if coords.blank?

    "https://www.google.com/maps/search/?api=1&query=#{coords}"
  end
end

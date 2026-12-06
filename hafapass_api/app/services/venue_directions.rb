# frozen_string_literal: true

require "bigdecimal"
require "erb"

module VenueDirections
  NON_PHYSICAL_VENUE_PATTERN = /\A(?:online|virtual|remote|livestream|live\s+stream|zoom|tba|tbd|to\s+be\s+announced|secret\s+location)\z/i

  PublicLocation = Data.define(:latitude, :longitude, :getting_there_notes) do
    def coordinates?
      !latitude.nil? && !longitude.nil?
    end
  end

  module_function

  def location_withheld?(event)
    return true unless event

    name = event.venue_name.to_s.strip
    address = event.venue_address.to_s.strip
    city = event.venue_city.to_s.strip

    # Check non-physical/withheld venue names and addresses BEFORE coordinates
    # so a TBA, Secret location, or Online event never leaks a linked venue pin.
    return true if name.present? && NON_PHYSICAL_VENUE_PATTERN.match?(name)
    return true if address.present? && NON_PHYSICAL_VENUE_PATTERN.match?(address)
    return true if name.blank? && address.blank? && city.blank? && !raw_coordinates?(event)

    false
  end

  def available?(event)
    !location_withheld?(event)
  end

  # Single server-side effective public location for APIs, emails, PDF, wallets,
  # and change notices. Returns nil whenever the event's location is withheld.
  def public_location(event)
    return nil unless available?(event)

    lat = event.respond_to?(:effective_latitude) ? event.effective_latitude&.to_f : nil
    lng = event.respond_to?(:effective_longitude) ? event.effective_longitude&.to_f : nil
    has_coords = !lat.nil? && !lng.nil?

    PublicLocation.new(
      latitude: has_coords ? lat : nil,
      longitude: has_coords ? lng : nil,
      getting_there_notes: event.respond_to?(:getting_there_notes) ? event.getting_there_notes.presence : nil
    )
  end

  def coordinates_available?(event)
    public_location(event)&.coordinates? == true
  end

  def raw_coordinates?(event)
    event.respond_to?(:has_coordinates?) && event.has_coordinates?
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

  def google_maps_locale(locale)
    raw = locale.to_s.strip.tr("_", "-")
    return nil if raw.blank?
    return nil unless raw.match?(/\A[a-z]{2,3}(?:-[a-z0-9]{2,8})*\z/i)

    parts = raw.downcase.split("-")
    case parts.first
    when "zh"
      parts.intersect?(%w[hant tw hk mo]) ? "zh-TW" : "zh-CN"
    when "fil"
      "tl"
    else
      parts.first
    end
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
  def google_maps_url(event, locale: nil)
    location = public_location(event)
    return nil unless location

    destination = if location.coordinates?
      formatted_coordinates(location.latitude, location.longitude)
    else
      query = destination_query(event)
      return nil if query.blank?

      ERB::Util.url_encode(query)
    end

    hl = google_maps_locale(locale)
    hl_param = hl ? "&hl=#{ERB::Util.url_encode(hl)}" : ""
    "https://www.google.com/maps/dir/?api=1&destination=#{destination}#{hl_param}"
  end

  def google_maps_check_url(latitude, longitude)
    coords = formatted_coordinates(latitude, longitude)
    return nil if coords.blank?

    "https://www.google.com/maps/search/?api=1&query=#{coords}"
  end
end

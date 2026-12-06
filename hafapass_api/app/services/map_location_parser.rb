# frozen_string_literal: true

require "bigdecimal"
require "ipaddr"
require "net/http"
require "resolv"
require "uri"

class MapLocationParser
  ALLOWED_HOSTS = %w[
    google.com
    www.google.com
    maps.google.com
    maps.app.goo.gl
    goo.gl
    maps.apple.com
  ].freeze

  SHORT_LINK_HOSTS = %w[maps.app.goo.gl goo.gl].freeze
  MAX_REDIRECTS = 5
  TIMEOUT_SECONDS = 3.0
  MAX_INPUT_LENGTH = 2048

  COORDINATE_PAIR_PATTERN = /\A\s*(?:loc:)?([+-]?\d{1,2}(?:\.\d+)?)\s*,\s*([+-]?\d{1,3}(?:\.\d+)?)(?:\s*\([^)]*\))?\s*\z/i
  BANG_3D_4D_PATTERN = /!3d([+-]?\d{1,2}(?:\.\d+)?)!4d([+-]?\d{1,3}(?:\.\d+)?)/
  AT_COORD_PATTERN = /@([+-]?\d{1,2}(?:\.\d+)?),([+-]?\d{1,3}(?:\.\d+)?)/
  COORDINATE_QUERY_KEYS = %w[daddr destination ll q query coordinate center].freeze

  NON_PUBLIC_RANGES = [
    IPAddr.new("0.0.0.0/8"),
    IPAddr.new("10.0.0.0/8"),
    IPAddr.new("100.64.0.0/10"),
    IPAddr.new("127.0.0.0/8"),
    IPAddr.new("169.254.0.0/16"),
    IPAddr.new("172.16.0.0/12"),
    IPAddr.new("192.0.0.0/24"),
    IPAddr.new("192.0.2.0/24"),
    IPAddr.new("192.168.0.0/16"),
    IPAddr.new("198.18.0.0/15"),
    IPAddr.new("198.51.100.0/24"),
    IPAddr.new("203.0.113.0/24"),
    IPAddr.new("224.0.0.0/4"),
    IPAddr.new("240.0.0.0/4"),
    IPAddr.new("::/128"),
    IPAddr.new("::1/128"),
    IPAddr.new("100::/64"),
    IPAddr.new("2001:db8::/32"),
    IPAddr.new("fc00::/7"),
    IPAddr.new("fe80::/10"),
    IPAddr.new("ff00::/8")
  ].freeze

  Result = Data.define(:latitude, :longitude, :error) do
    def success?
      error.nil? && !latitude.nil? && !longitude.nil?
    end
  end

  def self.call(input, resolver: Resolv, http_client: nil)
    new(input, resolver: resolver, http_client: http_client).call
  end

  def self.public_ip?(ip_string)
    ip = IPAddr.new(ip_string.to_s)
    ip = ip.native if ip.ipv4_mapped?
    NON_PUBLIC_RANGES.none? { |range| range.include?(ip) }
  rescue IPAddr::InvalidAddressError
    false
  end

  def initialize(input, resolver: Resolv, http_client: nil)
    @raw_input = input.to_s.strip
    @resolver = resolver
    @http_client = http_client
  end

  def call
    return failure("Enter a Google Maps or Apple Maps link, or coordinates like 13.5143, 144.8065.") if @raw_input.blank?
    return failure("Map location input is too long.") if @raw_input.length > MAX_INPUT_LENGTH

    if (coords = parse_coordinate_pair(@raw_input))
      return success(*coords)
    end

    uri = parse_allowed_uri(@raw_input)
    return uri if uri.is_a?(Result)

    if (coords = extract_coordinates_from_uri(uri))
      return success(*coords)
    end

    if short_link?(uri)
      return resolve_short_link(uri)
    end

    failure("Could not find coordinates in that maps link. Try copying the full URL or pasting latitude, longitude.")
  end

  private

  def parse_coordinate_pair(text)
    match = COORDINATE_PAIR_PATTERN.match(text.to_s)
    return nil unless match

    validate_coordinates(match[1], match[2])
  end

  def validate_coordinates(lat_str, lng_str)
    lat = BigDecimal(lat_str.to_s)
    lng = BigDecimal(lng_str.to_s)
    return nil unless lat.finite? && lng.finite?
    return nil unless lat >= -90 && lat <= 90 && lng >= -180 && lng <= 180

    [lat.round(6), lng.round(6)]
  rescue ArgumentError
    nil
  end

  def parse_allowed_uri(raw)
    uri = URI.parse(raw)
    unless uri.is_a?(URI::HTTP) || uri.is_a?(URI::HTTPS)
      return failure("Paste a Google Maps or Apple Maps link, or coordinates like 13.5143, 144.8065.")
    end
    return failure("Map links cannot include embedded credentials.") if uri.userinfo.present?
    return failure("Only standard HTTP/HTTPS ports are allowed for map links.") unless [80, 443].include?(uri.port)

    host = normalized_host(uri)
    unless ALLOWED_HOSTS.include?(host)
      return failure("Only Google Maps and Apple Maps links are supported.")
    end

    uri
  rescue URI::InvalidURIError
    failure("Paste a valid Google Maps or Apple Maps link, or coordinates like 13.5143, 144.8065.")
  end

  def normalized_host(uri)
    uri.host.to_s.downcase.chomp(".")
  end

  def short_link?(uri)
    host = normalized_host(uri)
    return true if host == "maps.app.goo.gl"
    return true if host == "goo.gl" && uri.path.to_s.start_with?("/maps")

    false
  end

  def extract_coordinates_from_uri(uri)
    full = uri.to_s

    # 1. Google Maps exact pin (!3d<lat>!4d<lng>) takes priority over viewport @lat,lng.
    if (bang = BANG_3D_4D_PATTERN.match(full))
      coords = validate_coordinates(bang[1], bang[2])
      return coords if coords
    end

    # 2. Query parameters (daddr, destination, ll, q, query, coordinate, center).
    if uri.query.present?
      params = URI.decode_www_form(uri.query)
      COORDINATE_QUERY_KEYS.each do |key|
        params.each do |param_key, param_value|
          next unless param_key.casecmp?(key)

          coords = parse_coordinate_pair(param_value)
          return coords if coords
        end
      end
    end

    # 3. Viewport/camera center (@lat,lng) in path or fragment.
    if (at_match = AT_COORD_PATTERN.match(full))
      coords = validate_coordinates(at_match[1], at_match[2])
      return coords if coords
    end

    nil
  rescue ArgumentError
    nil
  end

  def resolve_short_link(initial_uri)
    deadline = monotonic_now + TIMEOUT_SECONDS
    current_uri = initial_uri

    MAX_REDIRECTS.times do
      remaining = deadline - monotonic_now
      return failure("Timed out resolving that short maps link. Try opening it and pasting the full URL.") if remaining <= 0

      resolved_ip = resolve_public_ip(current_uri)
      return resolved_ip if resolved_ip.is_a?(Result)

      response = fetch_redirect(current_uri, resolved_ip: resolved_ip, timeout: remaining)
      return response if response.is_a?(Result)

      unless response.is_a?(Net::HTTPRedirection) && response["location"].present?
        return failure("That short maps link did not resolve to a location with coordinates.")
      end

      next_uri = join_and_validate_redirect(current_uri, response["location"])
      return next_uri if next_uri.is_a?(Result)

      if (coords = extract_coordinates_from_uri(next_uri))
        return success(*coords)
      end

      current_uri = next_uri
    end

    failure("Too many redirects while resolving that short maps link.")
  end

  def resolve_public_ip(uri)
    host = normalized_host(uri)
    addresses = @resolver.getaddresses(host)
    if addresses.empty?
      return failure("Could not resolve the maps link host.")
    end

    unless addresses.all? { |addr| self.class.public_ip?(addr) }
      return failure("Map link resolved to a restricted network address.")
    end

    addresses.first
  rescue Resolv::ResolvError, SocketError
    failure("Could not resolve the maps link host.")
  end

  def fetch_redirect(uri, resolved_ip:, timeout:)
    if @http_client
      return @http_client.call(uri, resolved_ip: resolved_ip, timeout: timeout)
    end

    http = Net::HTTP.new(uri.host, uri.port)
    http.ipaddr = resolved_ip
    http.use_ssl = uri.scheme == "https"
    http.open_timeout = timeout
    http.read_timeout = timeout
    http.write_timeout = timeout
    http.max_retries = 0

    request_path = uri.request_uri
    request = Net::HTTP::Get.new(request_path, { "User-Agent" => "HafaPass/1.0" })
    http.start do |conn|
      conn.request(request) do |res|
        # Never read the response body; we only inspect redirect Location headers.
        return res
      end
    end
  rescue Net::OpenTimeout, Net::ReadTimeout, Net::WriteTimeout, Timeout::Error
    failure("Timed out resolving that short maps link. Try opening it and pasting the full URL.")
  rescue SocketError, IOError, SystemCallError, OpenSSL::SSL::SSLError
    failure("Could not reach the maps service to resolve that short link.")
  end

  def join_and_validate_redirect(current_uri, location)
    joined = URI.join(current_uri, location.to_s.strip)
    parse_allowed_uri(joined.to_s)
  rescue URI::InvalidURIError
    failure("Maps link redirected to an invalid URL.")
  end

  def monotonic_now
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end

  def success(latitude, longitude)
    Result.new(latitude: latitude, longitude: longitude, error: nil)
  end

  def failure(message)
    Result.new(latitude: nil, longitude: nil, error: message)
  end
end

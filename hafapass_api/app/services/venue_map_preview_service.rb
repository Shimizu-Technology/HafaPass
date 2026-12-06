# frozen_string_literal: true

require "bigdecimal"
require "digest"
require "erb"
require "net/http"
require "uri"

class VenueMapPreviewService
  ENV_FLAG = "VENUE_MAP_PREVIEW_ENABLED"
  API_KEY_ENV = "GEOAPIFY_API_KEY"

  ENDPOINT = URI("https://maps.geoapify.com/v1/staticmap").freeze
  STYLE = "osm-bright"
  ZOOM = 16
  LOGICAL_WIDTH = 600
  LOGICAL_HEIGHT = 300
  SCALE_FACTOR = 2
  PIXEL_WIDTH = LOGICAL_WIDTH * SCALE_FACTOR
  PIXEL_HEIGHT = LOGICAL_HEIGHT * SCALE_FACTOR
  FORMAT = "jpeg"
  CONTENT_TYPE = "image/jpeg"
  MARKER_SPEC = "type:material;color:#c8372d;size:large"
  COORD_PRECISION = 5

  CACHE_TTL = 30.days
  OPEN_TIMEOUT = 2.0
  READ_TIMEOUT = 3.0
  WRITE_TIMEOUT = 2.0
  MAX_RESPONSE_BYTES = 1.megabyte
  RATE_LIMIT_BACKOFF_SECONDS = 60
  ERROR_BACKOFF_SECONDS = 15

  GLOBAL_BACKOFF_KEY = "venue_map_preview/geoapify_rate_limited"
  JPEG_SIGNATURE = "\xFF\xD8\xFF".b.freeze
  FETCH_STRIPES = Array.new(16) { Mutex.new }.freeze

  Result = Data.define(:data, :content_type, :cache_key, :version, :width, :height, :cached)

  class << self
    # Strictly OFF by default in every environment; requires explicit VENUE_MAP_PREVIEW_ENABLED=true.
    def enabled?(env: ENV)
      env[ENV_FLAG].to_s.strip == "true"
    end

    def configured?(env: ENV)
      env[API_KEY_ENV].to_s.strip.present?
    end

    def available?(env: ENV)
      enabled?(env: env) && configured?(env: env)
    end

    def round_coord(value)
      return nil if value.blank?

      decimal = BigDecimal(value.to_s).round(COORD_PRECISION)
      decimal = BigDecimal("0") if decimal.zero?
      decimal.to_s("F").sub(/\.0+\z/, "").sub(/(\.\d*?[1-9])0+\z/, '\1')
    rescue ArgumentError
      nil
    end

    def cache_key_for(latitude:, longitude:, zoom: ZOOM, width: LOGICAL_WIDTH, height: LOGICAL_HEIGHT,
      scale_factor: SCALE_FACTOR, style: STYLE, format: FORMAT)
      lat = round_coord(latitude)
      lng = round_coord(longitude)
      return nil if lat.blank? || lng.blank?

      "v1:#{style}:z#{zoom}:#{width}x#{height}@#{scale_factor}:#{format}:#{lat},#{lng}"
    end

    def version_token(cache_key)
      Digest::SHA256.hexdigest(cache_key.to_s)[0, 16]
    end

    def cache_key_for_location(location)
      return nil unless location&.coordinates?

      cache_key_for(latitude: location.latitude, longitude: location.longitude)
    end

    def metadata_for(event, env: ENV)
      return nil unless available?(env: env)
      return nil unless event&.publicly_showable?

      location = VenueDirections.public_location(event)
      key = cache_key_for_location(location)
      return nil if key.blank?

      {
        url: "/api/v1/events/#{ERB::Util.url_encode(event.slug)}/map_preview?v=#{version_token(key)}",
        width: PIXEL_WIDTH,
        height: PIXEL_HEIGHT
      }
    end

    def fetch_for_event(event, env: ENV)
      return nil unless available?(env: env)
      return nil unless event&.publicly_showable?

      location = VenueDirections.public_location(event)
      return nil unless location&.coordinates?

      fetch(latitude: location.latitude, longitude: location.longitude, env: env)
    end

    def fetch(latitude:, longitude:, env: ENV)
      return nil unless available?(env: env)

      lat = round_coord(latitude)
      lng = round_coord(longitude)
      return nil if lat.blank? || lng.blank?

      key = cache_key_for(latitude: lat, longitude: lng)
      version = version_token(key)

      cached = VenueMapPreview.find_by(lookup_key: key)
      return build_result(cached, version: version, cached: true) if cached&.fresh?

      stripe = FETCH_STRIPES[version.to_i(16) & (FETCH_STRIPES.length - 1)]
      stripe.synchronize do
        cached = VenueMapPreview.find_by(lookup_key: key)
        return build_result(cached, version: version, cached: true) if cached&.fresh?

        if backed_off?(version)
          return cached ? build_result(cached, version: version, cached: true) : nil
        end

        outcome = fetch_from_geoapify(lat: lat, lng: lng, api_key: env[API_KEY_ENV].to_s.strip)
        if outcome[:ok]
          bytes = outcome[:data]
          persist_cache!(key: key, data: bytes)
          return Result.new(
            data: bytes,
            content_type: CONTENT_TYPE,
            cache_key: key,
            version: version,
            width: PIXEL_WIDTH,
            height: PIXEL_HEIGHT,
            cached: false
          )
        end

        record_backoff(version, rate_limited: outcome[:rate_limited])
        cached ? build_result(cached, version: version, cached: true) : nil
      end
    end

    private

    def build_result(record, version:, cached:)
      Result.new(
        data: record.image_data,
        content_type: record.content_type,
        cache_key: record.lookup_key,
        version: version,
        width: record.width,
        height: record.height,
        cached: cached
      )
    end

    def persist_cache!(key:, data:)
      now = Time.current
      VenueMapPreview.upsert(
        {
          lookup_key: key,
          content_type: CONTENT_TYPE,
          image_data: data,
          byte_size: data.bytesize,
          width: PIXEL_WIDTH,
          height: PIXEL_HEIGHT,
          fetched_at: now,
          expires_at: now + CACHE_TTL,
          created_at: now,
          updated_at: now
        },
        unique_by: :lookup_key
      )
    rescue ActiveRecord::ActiveRecordError => error
      # Serving the fetched image still succeeds even if cache persistence fails transiently.
      Rails.logger.warn("[VenueMapPreview] Cache persistence failed (#{error.class})")
    end

    def backed_off?(version)
      Rails.cache.read(GLOBAL_BACKOFF_KEY).present? || Rails.cache.read(key_backoff_key(version)).present?
    end

    def record_backoff(version, rate_limited:)
      if rate_limited
        Rails.cache.write(GLOBAL_BACKOFF_KEY, true, expires_in: RATE_LIMIT_BACKOFF_SECONDS.seconds)
      else
        Rails.cache.write(key_backoff_key(version), true, expires_in: ERROR_BACKOFF_SECONDS.seconds)
      end
    end

    def key_backoff_key(version)
      "venue_map_preview/error_backoff/#{version}"
    end

    def fetch_from_geoapify(lat:, lng:, api_key:)
      query = URI.encode_www_form(
        style: STYLE,
        width: LOGICAL_WIDTH,
        height: LOGICAL_HEIGHT,
        scaleFactor: SCALE_FACTOR,
        center: "lonlat:#{lng},#{lat}",
        zoom: ZOOM,
        marker: "lonlat:#{lng},#{lat};#{MARKER_SPEC}",
        format: FORMAT,
        apiKey: api_key
      )
      request_path = "#{ENDPOINT.path}?#{query}"

      http = Net::HTTP.new(ENDPOINT.host, ENDPOINT.port)
      http.use_ssl = true
      http.open_timeout = OPEN_TIMEOUT
      http.read_timeout = READ_TIMEOUT
      http.write_timeout = WRITE_TIMEOUT
      http.max_retries = 0

      request = Net::HTTP::Get.new(request_path)
      request["Accept"] = CONTENT_TYPE

      response = http.start { |conn| conn.request(request) }

      unless response.is_a?(Net::HTTPSuccess)
        code = response.code.to_i
        Rails.logger.warn("[VenueMapPreview] Upstream returned status=#{code}")
        return { ok: false, rate_limited: code == 429 }
      end

      content_type = response["content-type"].to_s.split(";").first.to_s.strip.downcase
      body = response.body.to_s.b

      if content_type != CONTENT_TYPE || body.bytesize.zero? || body.bytesize > MAX_RESPONSE_BYTES ||
          !body.start_with?(JPEG_SIGNATURE)
        Rails.logger.warn("[VenueMapPreview] Upstream returned invalid image payload (content_type=#{content_type}, bytes=#{body.bytesize})")
        return { ok: false, rate_limited: false }
      end

      { ok: true, data: body }
    rescue Timeout::Error, Net::OpenTimeout, Net::ReadTimeout, Net::WriteTimeout,
      Net::HTTPError, Net::HTTPBadResponse, SocketError, IOError, SystemCallError,
      OpenSSL::SSL::SSLError => error
      # Never log error.message or URI so GEOAPIFY_API_KEY cannot leak into logs.
      Rails.logger.warn("[VenueMapPreview] Upstream request error (#{error.class})")
      { ok: false, rate_limited: false }
    end
  end
end

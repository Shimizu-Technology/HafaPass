# frozen_string_literal: true

require "bigdecimal"
require "digest"
require "erb"
require "net/http"
require "uri"
require "zlib"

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
  OPEN_TIMEOUT = 1.5
  READ_TIMEOUT = 2.0
  WRITE_TIMEOUT = 1.5
  STREAM_DEADLINE_SECONDS = 2.5
  MAX_RESPONSE_BYTES = 1.megabyte

  # Backoff state lives in Rails.cache (per-process :memory_store in production),
  # which is acceptable as a single-dyno / per-worker circuit breaker against Geoapify stalls.
  RATE_LIMIT_BACKOFF_SECONDS = 60
  AUTH_BACKOFF_SECONDS = 300
  UPSTREAM_ERROR_BACKOFF_SECONDS = 30
  ERROR_BACKOFF_SECONDS = 15

  GLOBAL_BACKOFF_KEY = "venue_map_preview/geoapify_global_backoff"
  AUTH_ALERT_KEY = "venue_map_preview/geoapify_auth_alert"
  JPEG_SIGNATURE = "\xFF\xD8\xFF".b.freeze
  FETCH_STRIPES = Array.new(16) { Mutex.new }.freeze

  Result = Data.define(:data, :content_type, :cache_key, :version, :width, :height, :cached)

  class RejectedResponseError < StandardError
    attr_reader :outcome

    def initialize(outcome)
      @outcome = outcome
      super("rejected response")
    end
  end
  class ResponseTooLargeError < StandardError; end
  class StreamDeadlineError < StandardError; end
  private_constant :RejectedResponseError, :ResponseTooLargeError, :StreamDeadlineError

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

      decimal = BigDecimal(value.to_s)
      return nil unless decimal.finite?

      decimal = decimal.round(COORD_PRECISION)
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

      # Query lightweight metadata first so cache misses and expired refreshes
      # do not load the full image_data blob twice.
      meta = find_cache_meta(key)
      if meta&.fresh?
        cached = serve_cached(meta, version: version)
        return cached if cached
      end

      # Non-blocking try_lock (matching EventsController#fetch_with_deadline) so
      # a slow Geoapify call never queues or stalls other Puma threads (RAILS_MAX_THREADS=3).
      # The 16 stripes are shared across coordinate keys, so a cold request landing on
      # a busy stripe returns nil (a no-store 503) and resolves itself on the next view.
      stripe = FETCH_STRIPES[version.to_i(16) & (FETCH_STRIPES.length - 1)]
      return serve_cached(meta, version: version) unless stripe.try_lock

      begin
        meta = find_cache_meta(key)
        if meta&.fresh?
          cached = serve_cached(meta, version: version)
          return cached if cached
        end

        return serve_cached(meta, version: version) if backed_off?(version)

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

        record_backoff(version, failure_kind: outcome[:failure_kind], status: outcome[:status])
        serve_cached(meta, version: version)
      ensure
        stripe.unlock
      end
    end

    private

    def find_cache_meta(key)
      VenueMapPreview.select(:id, :lookup_key, :expires_at).find_by(lookup_key: key)
    end

    def serve_cached(meta, version:)
      return nil unless meta

      record = VenueMapPreview.find_by(id: meta.id)
      return nil unless record

      build_result(record, version: version, cached: true)
    end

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
      VenueMapPreview.transaction(requires_new: true) do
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
          unique_by: :lookup_key,
          record_timestamps: false,
          update_only: %i[content_type image_data byte_size width height fetched_at expires_at updated_at]
        )
      end
    rescue ActiveRecord::ActiveRecordError => error
      # Serving the fetched image still succeeds even if cache persistence fails transiently.
      Rails.logger.warn("[VenueMapPreview] Cache persistence failed (#{error.class})")
    end

    def backed_off?(version)
      Rails.cache.read(GLOBAL_BACKOFF_KEY).present? || Rails.cache.read(key_backoff_key(version)).present?
    end

    def record_backoff(version, failure_kind:, status: nil)
      case failure_kind
      when :auth
        Rails.cache.write(GLOBAL_BACKOFF_KEY, true, expires_in: AUTH_BACKOFF_SECONDS.seconds)
        report_auth_failure_once(status: status)
      when :rate_limited
        Rails.cache.write(GLOBAL_BACKOFF_KEY, true, expires_in: RATE_LIMIT_BACKOFF_SECONDS.seconds)
      when :upstream_error
        Rails.cache.write(GLOBAL_BACKOFF_KEY, true, expires_in: UPSTREAM_ERROR_BACKOFF_SECONDS.seconds)
      else
        Rails.cache.write(key_backoff_key(version), true, expires_in: ERROR_BACKOFF_SECONDS.seconds)
      end
    end

    def report_auth_failure_once(status:)
      return if Rails.cache.read(AUTH_ALERT_KEY).present?

      Rails.cache.write(AUTH_ALERT_KEY, true, expires_in: AUTH_BACKOFF_SECONDS.seconds)
      return unless defined?(Sentry)

      # Report without key, URL, or response body so secrets never leave the server.
      Sentry.capture_message(
        "VenueMapPreview Geoapify authentication failed (status=#{status})",
        level: :error
      )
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
      http.use_ssl = (ENDPOINT.scheme == "https")
      http.open_timeout = OPEN_TIMEOUT
      http.read_timeout = READ_TIMEOUT
      http.write_timeout = WRITE_TIMEOUT
      http.max_retries = 0

      request = Net::HTTP::Get.new(request_path)
      request["Accept"] = CONTENT_TYPE

      outcome = nil
      http.start do |conn|
        conn.request(request) do |response|
          outcome = process_geoapify_response(response)
        end
      end
      outcome || { ok: false, failure_kind: :upstream_error }
    rescue RejectedResponseError => error
      error.outcome
    rescue ResponseTooLargeError
      Rails.logger.warn("[VenueMapPreview] Upstream response exceeded byte limit")
      { ok: false, failure_kind: :invalid_response }
    rescue StreamDeadlineError
      Rails.logger.warn("[VenueMapPreview] Upstream stream exceeded deadline")
      { ok: false, failure_kind: :upstream_error }
    rescue Timeout::Error, Net::ProtocolError, Net::HTTPHeaderSyntaxError,
      SocketError, IOError, SystemCallError, OpenSSL::SSL::SSLError, Zlib::Error => error
      # Never log error.message or URI so GEOAPIFY_API_KEY cannot leak into logs.
      Rails.logger.warn("[VenueMapPreview] Upstream request error (#{error.class})")
      { ok: false, failure_kind: :upstream_error }
    end

    def process_geoapify_response(response)
      # Raise RejectedResponseError on every early rejection so execution exits
      # conn.request and http.start immediately without Net::HTTP draining an
      # uncapped response body from the socket.
      unless response.is_a?(Net::HTTPSuccess)
        code = response.code.to_i
        Rails.logger.warn("[VenueMapPreview] Upstream returned status=#{code}")
        raise RejectedResponseError, { ok: false, failure_kind: classify_http_failure(code), status: code }
      end

      content_type = response["content-type"].to_s.split(";").first.to_s.strip.downcase
      unless content_type == CONTENT_TYPE
        Rails.logger.warn("[VenueMapPreview] Upstream returned invalid content_type=#{content_type}")
        raise RejectedResponseError, { ok: false, failure_kind: :invalid_response }
      end

      unless valid_content_length?(response["content-length"])
        Rails.logger.warn("[VenueMapPreview] Upstream returned invalid Content-Length")
        raise RejectedResponseError, { ok: false, failure_kind: :invalid_response }
      end

      body = read_capped_body(response)
      if body.bytesize.zero? || !body.start_with?(JPEG_SIGNATURE)
        Rails.logger.warn("[VenueMapPreview] Upstream returned invalid image payload (bytes=#{body.bytesize})")
        raise RejectedResponseError, { ok: false, failure_kind: :invalid_response }
      end

      { ok: true, data: body }
    end

    def classify_http_failure(code)
      case code
      when 401, 403 then :auth
      when 402, 429 then :rate_limited
      when 500..599 then :upstream_error
      else :invalid_response
      end
    end

    def valid_content_length?(raw)
      return true if raw.nil?

      text = raw.to_s.strip
      return false unless text.match?(/\A\d+\z/)

      text.to_i.between?(1, MAX_RESPONSE_BYTES)
    end

    def read_capped_body(response)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + STREAM_DEADLINE_SECONDS
      buffer = String.new(encoding: Encoding::BINARY)

      response.read_body do |chunk|
        raise StreamDeadlineError if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

        chunk_bytes = chunk.to_s.b
        raise ResponseTooLargeError if buffer.bytesize + chunk_bytes.bytesize > MAX_RESPONSE_BYTES

        buffer << chunk_bytes
      end

      buffer
    end
  end
end

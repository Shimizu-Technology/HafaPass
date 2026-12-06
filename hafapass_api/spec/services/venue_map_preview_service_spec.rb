# frozen_string_literal: true

require "rails_helper"

RSpec.describe VenueMapPreviewService, :webmock do
  include ActiveSupport::Testing::TimeHelpers

  let(:api_key) { "test-geoapify-secret-key-987654" }
  let(:valid_jpeg) { "\xFF\xD8\xFF\xE0\x00\x10JFIF\x00\x01\x01\x00\x00\x01\x00\x01\x00\x00\xFF\xD9".b }
  let(:alternate_jpeg) { "\xFF\xD8\xFF\xE0\x00\x10JFIF\x00\x01\x01\x00\x00\x01\x00\x01\x00\x00ALT\xFF\xD9".b }
  let(:organization) { create(:organization) }
  let(:profile) { create(:organizer_profile, :verified, organization: organization) }
  let(:event) do
    create(:event, :published,
      organization: organization,
      organizer_profile: profile,
      venue_name: "UOG Calvo Field House",
      venue_address: "303 University Dr, Mangilao",
      venue_city: "Mangilao",
      latitude: 13.431051,
      longitude: 144.800123)
  end

  def enabled_env(overrides = {})
    {
      "VENUE_MAP_PREVIEW_ENABLED" => "true",
      "GEOAPIFY_API_KEY" => api_key
    }.merge(overrides)
  end

  describe "feature flag, configuration, and coordinate rounding" do
    it "is off by default and requires explicit true plus a Geoapify key" do
      expect(described_class.enabled?(env: {})).to be(false)
      expect(described_class.available?(env: {})).to be(false)
      expect(described_class.available?(env: { "VENUE_MAP_PREVIEW_ENABLED" => "false", "GEOAPIFY_API_KEY" => api_key })).to be(false)
      expect(described_class.available?(env: { "VENUE_MAP_PREVIEW_ENABLED" => "1", "GEOAPIFY_API_KEY" => api_key })).to be(false)
      expect(described_class.available?(env: { "VENUE_MAP_PREVIEW_ENABLED" => "true", "GEOAPIFY_API_KEY" => "" })).to be(false)
      expect(described_class.available?(env: enabled_env)).to be(true)
    end

    it "returns nil metadata and makes no outbound call when disabled or missing key" do
      expect(described_class.metadata_for(event, env: {})).to be_nil
      expect(described_class.fetch_for_event(event, env: {})).to be_nil
      expect(described_class.fetch_for_event(event, env: { "VENUE_MAP_PREVIEW_ENABLED" => "true" })).to be_nil
      expect(WebMock).not_to have_requested(:any, /geoapify/)
    end

    it "returns nil from round_coord for non-finite or unparseable values" do
      expect(described_class.round_coord(Float::INFINITY)).to be_nil
      expect(described_class.round_coord(-Float::INFINITY)).to be_nil
      expect(described_class.round_coord(Float::NAN)).to be_nil
      expect(described_class.round_coord("Infinity")).to be_nil
      expect(described_class.round_coord("NaN")).to be_nil
      expect(described_class.round_coord("not-a-number")).to be_nil
      expect(described_class.round_coord("-0.000001")).to eq("0")
    end
  end

  describe "privacy and visibility rules" do
    it "returns nil for TBA, Online, Secret location, coordinate-less, and draft events even with a pinned venue" do
      pinned_venue = create(:venue, latitude: 13.514321, longitude: 144.806543)
      tba_event = create(:event, :published, organization: organization, organizer_profile: profile,
        venue: pinned_venue, latitude: 13.514321, longitude: 144.806543)
      tba_event.update!(venue_name: "TBA")
      online_event = create(:event, :published, organization: organization, organizer_profile: profile,
        venue: pinned_venue, latitude: 13.514321, longitude: 144.806543)
      online_event.update!(venue_name: "Online")
      no_coords_event = create(:event, :published, organization: organization, organizer_profile: profile,
        venue: nil, venue_name: "Tumon Sands", latitude: nil, longitude: nil)
      draft_event = create(:event, status: :draft, organization: organization, organizer_profile: profile,
        venue_name: "Tumon Sands", latitude: 13.514321, longitude: 144.806543)

      [tba_event, online_event, no_coords_event, draft_event].each do |hidden|
        expect(described_class.metadata_for(hidden, env: enabled_env)).to be_nil
        expect(described_class.fetch_for_event(hidden, env: enabled_env)).to be_nil
      end
      expect(WebMock).not_to have_requested(:any, /geoapify/)
    end
  end

  describe "fetching, durable caching, and coordinate invalidation" do
    it "fetches osm-bright JPEG from Geoapify once and serves subsequent calls from PostgreSQL cache" do
      stub = stub_request(:get, "https://maps.geoapify.com/v1/staticmap")
        .with(query: hash_including(
          "style" => "osm-bright",
          "width" => "600",
          "height" => "300",
          "scaleFactor" => "2",
          "zoom" => "16",
          "center" => "lonlat:144.80012,13.43105",
          "format" => "jpeg",
          "apiKey" => api_key
        ))
        .to_return(status: 200, body: valid_jpeg, headers: { "Content-Type" => "image/jpeg" })

      first = described_class.fetch_for_event(event, env: enabled_env)
      expect(first).not_to be_nil
      expect(first.cached).to be(false)
      expect(first.data).to eq(valid_jpeg)
      expect(first.content_type).to eq("image/jpeg")
      expect(first.width).to eq(1200)
      expect(first.height).to eq(600)
      expect(VenueMapPreview.count).to eq(1)

      # Nearby coordinate that rounds to the same 5-decimal pin hits the durable cache.
      second = described_class.fetch(latitude: 13.431054, longitude: 144.800124, env: enabled_env)
      expect(second.cached).to be(true)
      expect(second.data).to eq(valid_jpeg)
      expect(second.version).to eq(first.version)
      expect(stub).to have_been_requested.once
    end

    it "produces a new cache key, URL version, and Geoapify fetch when event coordinates change" do
      stub_a = stub_request(:get, "https://maps.geoapify.com/v1/staticmap")
        .with(query: hash_including("center" => "lonlat:144.80012,13.43105"))
        .to_return(status: 200, body: valid_jpeg, headers: { "Content-Type" => "image/jpeg" })
      stub_b = stub_request(:get, "https://maps.geoapify.com/v1/staticmap")
        .with(query: hash_including("center" => "lonlat:144.7501,13.4765"))
        .to_return(status: 200, body: alternate_jpeg, headers: { "Content-Type" => "image/jpeg" })

      meta_before = described_class.metadata_for(event, env: enabled_env)
      res_before = described_class.fetch_for_event(event, env: enabled_env)

      event.update!(latitude: 13.476500, longitude: 144.750100)
      meta_after = described_class.metadata_for(event, env: enabled_env)
      res_after = described_class.fetch_for_event(event, env: enabled_env)

      expect(meta_after[:url]).not_to eq(meta_before[:url])
      expect(res_after.version).not_to eq(res_before.version)
      expect(res_after.data).to eq(alternate_jpeg)
      expect(stub_a).to have_been_requested.once
      expect(stub_b).to have_been_requested.once
      expect(VenueMapPreview.count).to eq(2)
    end

    it "produces a new preview URL and fetches a fresh image when a linked venue's own coordinates change" do
      venue = create(:venue, latitude: 13.514321, longitude: 144.806543)
      inheriting_event = create(:event, :published, organization: organization, organizer_profile: profile,
        venue: venue, latitude: nil, longitude: nil)

      stub_a = stub_request(:get, "https://maps.geoapify.com/v1/staticmap")
        .with(query: hash_including("center" => "lonlat:144.80654,13.51432"))
        .to_return(status: 200, body: valid_jpeg, headers: { "Content-Type" => "image/jpeg" })
      stub_b = stub_request(:get, "https://maps.geoapify.com/v1/staticmap")
        .with(query: hash_including("center" => "lonlat:144.79123,13.48901"))
        .to_return(status: 200, body: alternate_jpeg, headers: { "Content-Type" => "image/jpeg" })

      meta_before = described_class.metadata_for(inheriting_event, env: enabled_env)
      first = described_class.fetch_for_event(inheriting_event, env: enabled_env)
      expect(first.data).to eq(valid_jpeg)

      venue.update!(latitude: 13.489012, longitude: 144.791234)
      inheriting_event.reload

      meta_after = described_class.metadata_for(inheriting_event, env: enabled_env)
      second = described_class.fetch_for_event(inheriting_event, env: enabled_env)

      expect(meta_after[:url]).not_to eq(meta_before[:url])
      expect(second.version).not_to eq(first.version)
      expect(second.data).to eq(alternate_jpeg)
      expect(stub_a).to have_been_requested.once
      expect(stub_b).to have_been_requested.once
    end

    it "preserves created_at when refreshing an expired row via upsert" do
      key = described_class.cache_key_for(latitude: event.latitude, longitude: event.longitude)
      original_created_at = 45.days.ago.change(usec: 0)
      row = VenueMapPreview.create!(
        lookup_key: key,
        content_type: "image/jpeg",
        image_data: valid_jpeg,
        byte_size: valid_jpeg.bytesize,
        width: 1200,
        height: 600,
        fetched_at: original_created_at,
        expires_at: 10.days.ago,
        created_at: original_created_at,
        updated_at: original_created_at
      )

      stub_request(:get, /maps\.geoapify\.com/)
        .to_return(status: 200, body: alternate_jpeg, headers: { "Content-Type" => "image/jpeg" })

      refreshed = described_class.fetch_for_event(event, env: enabled_env)
      expect(refreshed.cached).to be(false)
      expect(refreshed.data).to eq(alternate_jpeg)

      row.reload
      expect(row.created_at.to_i).to eq(original_created_at.to_i)
      expect(row.image_data).to eq(alternate_jpeg)
      expect(row.expires_at).to be > Time.current
    end
  end

  describe "non-blocking concurrency" do
    it "returns nil immediately on cold cache when the stripe lock is already held instead of blocking" do
      key = described_class.cache_key_for(latitude: event.latitude, longitude: event.longitude)
      version = described_class.version_token(key)
      stripe = described_class::FETCH_STRIPES[version.to_i(16) & (described_class::FETCH_STRIPES.length - 1)]

      stripe.lock
      begin
        result = described_class.fetch_for_event(event, env: enabled_env)
        expect(result).to be_nil
        expect(WebMock).not_to have_requested(:any, /geoapify/)
      ensure
        stripe.unlock
      end
    end

    it "serves an expired cached image immediately when the stripe lock is already held" do
      key = described_class.cache_key_for(latitude: event.latitude, longitude: event.longitude)
      version = described_class.version_token(key)
      stripe = described_class::FETCH_STRIPES[version.to_i(16) & (described_class::FETCH_STRIPES.length - 1)]

      VenueMapPreview.create!(
        lookup_key: key,
        content_type: "image/jpeg",
        image_data: valid_jpeg,
        byte_size: valid_jpeg.bytesize,
        width: 1200,
        height: 600,
        fetched_at: 40.days.ago,
        expires_at: 10.days.ago
      )

      stripe.lock
      begin
        result = described_class.fetch_for_event(event, env: enabled_env)
        expect(result).not_to be_nil
        expect(result.cached).to be(true)
        expect(result.data).to eq(valid_jpeg)
        expect(WebMock).not_to have_requested(:any, /geoapify/)
      ensure
        stripe.unlock
      end
    end
  end

  describe "graceful degradation, payload validation, and secret protection" do
    let(:logged) { [] }

    before do
      allow(Rails.logger).to receive(:warn) { |msg| logged << msg.to_s }
    end

    it "returns nil on request timeout without leaking the API key in logs" do
      stub_request(:get, /maps\.geoapify\.com/).to_timeout
      expect(described_class.fetch_for_event(event, env: enabled_env)).to be_nil
      expect(logged).not_to be_empty
      expect(logged.join("\n")).not_to include(api_key)
    end

    it "returns nil on HTTP 429 rate-limit response without leaking the API key in logs" do
      stub_request(:get, /maps\.geoapify\.com/).to_return(status: 429, body: "rate limit #{api_key}")
      expect(described_class.fetch_for_event(event, env: enabled_env)).to be_nil
      expect(logged).not_to be_empty
      expect(logged.join("\n")).not_to include(api_key)
    end

    it "returns nil when upstream returns a non-JPEG Content-Type without leaking the API key" do
      stub_request(:get, /maps\.geoapify\.com/)
        .to_return(status: 200, body: "<html>#{api_key}</html>", headers: { "Content-Type" => "text/html" })
      expect(described_class.fetch_for_event(event, env: enabled_env)).to be_nil
      expect(logged).not_to be_empty
      expect(logged.join("\n")).not_to include(api_key)
    end

    it "returns nil when upstream returns image/jpeg Content-Type with non-JPEG bytes" do
      stub_request(:get, /maps\.geoapify\.com/)
        .to_return(status: 200, body: "not-a-jpeg", headers: { "Content-Type" => "image/jpeg" })
      expect(described_class.fetch_for_event(event, env: enabled_env)).to be_nil
      expect(logged).not_to be_empty
    end

    it "rejects an oversized response body while streaming without caching it" do
      oversized = valid_jpeg + ("0".b * described_class::MAX_RESPONSE_BYTES)
      stub_request(:get, /maps\.geoapify\.com/)
        .to_return(status: 200, body: oversized, headers: { "Content-Type" => "image/jpeg" })

      expect(described_class.fetch_for_event(event, env: enabled_env)).to be_nil
      expect(VenueMapPreview.count).to eq(0)
      expect(logged.join("\n")).to include("exceeded byte limit")
    end

    it "rejects an oversized or malformed Content-Length header before reading the body" do
      stub_request(:get, /maps\.geoapify\.com/)
        .to_return(status: 200, body: valid_jpeg, headers: {
          "Content-Type" => "image/jpeg",
          "Content-Length" => (described_class::MAX_RESPONSE_BYTES + 1).to_s
        })
      expect(described_class.fetch_for_event(event, env: enabled_env)).to be_nil

      stub_request(:get, /maps\.geoapify\.com/)
        .to_return(status: 200, body: valid_jpeg, headers: {
          "Content-Type" => "image/jpeg",
          "Content-Length" => "not-a-number"
        })
      expect(described_class.fetch_for_event(event, env: enabled_env)).to be_nil
      expect(VenueMapPreview.count).to eq(0)
    end

    it "serves an expired cached image as fallback if Geoapify fails during refresh" do
      key = described_class.cache_key_for(latitude: event.latitude, longitude: event.longitude)
      VenueMapPreview.create!(
        lookup_key: key,
        content_type: "image/jpeg",
        image_data: valid_jpeg,
        byte_size: valid_jpeg.bytesize,
        width: 1200,
        height: 600,
        fetched_at: 40.days.ago,
        expires_at: 10.days.ago
      )

      stub_request(:get, /maps\.geoapify\.com/).to_return(status: 503, body: "unavailable")
      result = described_class.fetch_for_event(event, env: enabled_env)

      expect(result).not_to be_nil
      expect(result.cached).to be(true)
      expect(result.data).to eq(valid_jpeg)
    end
  end

  describe "global backoff and Sentry alerting with a real memory cache store" do
    let(:memory_cache) { ActiveSupport::Cache::MemoryStore.new }

    before do
      allow(Rails).to receive(:cache).and_return(memory_cache)
    end

    it "trips global backoff across different coordinates after a timeout" do
      stub = stub_request(:get, /maps\.geoapify\.com/).to_timeout

      expect(described_class.fetch(latitude: 13.43105, longitude: 144.80012, env: enabled_env)).to be_nil
      expect(described_class.fetch(latitude: 13.51432, longitude: 144.80654, env: enabled_env)).to be_nil
      expect(stub).to have_been_requested.once
    end

    it "trips global backoff across different coordinates after a 5xx response" do
      stub = stub_request(:get, /maps\.geoapify\.com/).to_return(status: 503, body: "upstream error")

      expect(described_class.fetch(latitude: 13.43105, longitude: 144.80012, env: enabled_env)).to be_nil
      expect(described_class.fetch(latitude: 13.51432, longitude: 144.80654, env: enabled_env)).to be_nil
      expect(stub).to have_been_requested.once
    end

    it "trips global backoff across different coordinates after a 429 or 402 response" do
      stub_429 = stub_request(:get, /maps\.geoapify\.com/).to_return(status: 429, body: "Too Many Requests")

      expect(described_class.fetch(latitude: 13.43105, longitude: 144.80012, env: enabled_env)).to be_nil
      expect(described_class.fetch(latitude: 13.51432, longitude: 144.80654, env: enabled_env)).to be_nil
      expect(stub_429).to have_been_requested.once

      memory_cache.clear
      WebMock.reset!
      stub_402 = stub_request(:get, /maps\.geoapify\.com/).to_return(status: 402, body: "Quota exceeded")

      expect(described_class.fetch(latitude: 13.43105, longitude: 144.80012, env: enabled_env)).to be_nil
      expect(described_class.fetch(latitude: 13.51432, longitude: 144.80654, env: enabled_env)).to be_nil
      expect(stub_402).to have_been_requested.once
    end

    it "trips global backoff on 401/403 and alerts Sentry once per backoff window without leaking the key" do
      sentry_messages = []
      allow(Sentry).to receive(:capture_message) { |msg, **_opts| sentry_messages << msg }

      stub = stub_request(:get, /maps\.geoapify\.com/).to_return(status: 403, body: "invalid key #{api_key}")

      expect(described_class.fetch(latitude: 13.43105, longitude: 144.80012, env: enabled_env)).to be_nil
      expect(described_class.fetch(latitude: 13.51432, longitude: 144.80654, env: enabled_env)).to be_nil
      expect(stub).to have_been_requested.once
      expect(sentry_messages.length).to eq(1)
      expect(sentry_messages.first).to include("status=403")
      expect(sentry_messages.first).not_to include(api_key)
      expect(sentry_messages.first).not_to include("https://")
    end
  end
end

RSpec.describe "VenueMapPreviewService socket abort on rejected responses" do
  it "closes the socket immediately without draining an oversized trickled body" do
    require "socket"

    server = TCPServer.new("127.0.0.1", 0)
    port = server.addr[1]
    bytes_written = 0
    stop_flag = false

    server_thread = Thread.new do
      client = server.accept
      # Drain request headers until blank line.
      while (line = client.gets) && line != "\r\n"; end

      headers = [
        "HTTP/1.1 200 OK",
        "Content-Type: image/jpeg",
        "Content-Length: 8388608",
        "Connection: close",
        "",
        ""
      ].join("\r\n")
      client.write(headers)
      client.flush

      # Slowly trickle an 8 MiB body; the client must abort immediately on Content-Length.
      chunk = "A" * 4096
      50.times do
        break if stop_flag

        sleep 0.1
        client.write(chunk)
        client.flush
        bytes_written += chunk.bytesize
      end
    rescue Errno::EPIPE, Errno::ECONNRESET, IOError, Errno::EBADF
      # Expected once Net::HTTP aborts and closes the socket.
    ensure
      client&.close
    end

    stub_const("VenueMapPreviewService::ENDPOINT", URI("http://127.0.0.1:#{port}/v1/staticmap"))
    env = { "VENUE_MAP_PREVIEW_ENABLED" => "true", "GEOAPIFY_API_KEY" => "socket-test-key" }

    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    result = VenueMapPreviewService.fetch(latitude: 13.43105, longitude: 144.80012, env: env)
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

    expect(result).to be_nil
    expect(elapsed).to be < 0.5
    expect(bytes_written).to be < 65_536
  ensure
    stop_flag = true
    server&.close
    server_thread&.join(2)
  end
end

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

  describe "feature flag and configuration" do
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
  end

  describe "privacy and visibility rules" do
    it "returns nil for TBA, Online, Secret location, and coordinate-less events even with a pinned venue" do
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

    it "produces a new cache key, URL version, and Geoapify fetch when coordinates change" do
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
  end

  describe "graceful degradation and secret protection" do
    it "returns nil on timeouts, HTTP errors, and non-JPEG payloads without leaking the API key in logs" do
      logged = []
      allow(Rails.logger).to receive(:warn) { |msg| logged << msg.to_s }

      stub_request(:get, /maps\.geoapify\.com/).to_timeout
      expect(described_class.fetch_for_event(event, env: enabled_env)).to be_nil

      stub_request(:get, /maps\.geoapify\.com/).to_return(status: 429, body: "rate limit #{api_key}")
      expect(described_class.fetch_for_event(event, env: enabled_env)).to be_nil

      stub_request(:get, /maps\.geoapify\.com/)
        .to_return(status: 200, body: "<html>#{api_key}</html>", headers: { "Content-Type" => "text/html" })
      expect(described_class.fetch_for_event(event, env: enabled_env)).to be_nil

      stub_request(:get, /maps\.geoapify\.com/)
        .to_return(status: 200, body: "not-a-jpeg", headers: { "Content-Type" => "image/jpeg" })
      expect(described_class.fetch_for_event(event, env: enabled_env)).to be_nil

      expect(logged).not_to be_empty
      expect(logged.join("\n")).not_to include(api_key)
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

    it "backs off after a 429 rate-limit response when Rails.cache is active" do
      memory_cache = ActiveSupport::Cache::MemoryStore.new
      allow(Rails).to receive(:cache).and_return(memory_cache)

      stub = stub_request(:get, /maps\.geoapify\.com/).to_return(status: 429, body: "Too Many Requests")

      expect(described_class.fetch_for_event(event, env: enabled_env)).to be_nil
      expect(described_class.fetch_for_event(event, env: enabled_env)).to be_nil
      expect(stub).to have_been_requested.once
    end
  end
end

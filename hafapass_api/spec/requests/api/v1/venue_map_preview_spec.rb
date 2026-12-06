# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Venue map preview API", :webmock, type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:api_key) { "secret-geoapify-request-key-4242" }
  let(:valid_jpeg) { "\xFF\xD8\xFF\xE0\x00\x10JFIF\x00\x01\x01\x00\x00\x01\x00\x01\x00\x00\xFF\xD9".b }
  let(:updated_jpeg) { "\xFF\xD8\xFF\xE0\x00\x10JFIF\x00\x01\x01\x00\x00\x01\x00\x01\x00\x00NEW\xFF\xD9".b }
  let(:organization) { create(:organization) }
  let(:profile) { create(:organizer_profile, :verified, organization: organization) }
  let(:venue) do
    create(:venue, name: "Tumon Bay Pavilion", address: "123 Pale San Vitores Rd", village: "Tumon",
      latitude: 13.514321, longitude: 144.806543)
  end
  let(:event) do
    create(:event, :published, organization: organization, organizer_profile: profile,
      venue: venue, latitude: nil, longitude: nil)
  end

  def with_map_preview_env(enabled: "true", key: api_key)
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("VENUE_MAP_PREVIEW_ENABLED").and_return(enabled)
    allow(ENV).to receive(:[]).with("GEOAPIFY_API_KEY").and_return(key)
  end

  describe "GET /api/v1/events/:slug and GET /api/v1/events/:slug/map_preview" do
    it "omits map_preview and returns 404 when VENUE_MAP_PREVIEW_ENABLED is off" do
      with_map_preview_env(enabled: nil, key: api_key)

      get "/api/v1/events/#{event.slug}"
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["map_preview"]).to be_nil
      expect(response.body).not_to include(api_key)

      get "/api/v1/events/#{event.slug}/map_preview"
      expect(response).to have_http_status(:not_found)
      expect(response.headers["Cache-Control"]).to include("no-store")
      expect(WebMock).not_to have_requested(:any, /geoapify/)
    end

    it "omits map_preview and returns 404 when GEOAPIFY_API_KEY is missing" do
      with_map_preview_env(enabled: "true", key: nil)

      get "/api/v1/events/#{event.slug}"
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["map_preview"]).to be_nil

      get "/api/v1/events/#{event.slug}/map_preview"
      expect(response).to have_http_status(:not_found)
      expect(WebMock).not_to have_requested(:any, /geoapify/)
    end

    it "exposes a versioned first-party map_preview URL, caches the Geoapify image, and never leaks the API key" do
      with_map_preview_env
      stub = stub_request(:get, "https://maps.geoapify.com/v1/staticmap")
        .with(query: hash_including(
          "style" => "osm-bright",
          "center" => "lonlat:144.80654,13.51432",
          "apiKey" => api_key
        ))
        .to_return(status: 200, body: valid_jpeg, headers: { "Content-Type" => "image/jpeg" })

      get "/api/v1/events/#{event.slug}"
      expect(response).to have_http_status(:ok)
      preview = response.parsed_body["map_preview"]
      expect(preview).to include("width" => 1200, "height" => 600)
      expect(preview["url"]).to match(%r{\A/api/v1/events/#{Regexp.escape(event.slug)}/map_preview\?v=[0-9a-f]{16}\z})
      expect(response.body).not_to include(api_key)
      expect(response.body).not_to include("geoapify")

      # First image fetch calls Geoapify and sends immutable long-lived cache headers.
      get preview["url"]
      expect(response).to have_http_status(:ok)
      expect(response.media_type).to eq("image/jpeg")
      expect(response.body.b).to eq(valid_jpeg)
      expect(response.headers["Cache-Control"]).to include("public", "immutable")
      expect(response.headers["X-Content-Type-Options"]).to eq("nosniff")
      expect(response.headers["Cross-Origin-Resource-Policy"]).to eq("cross-origin")
      expect(response.headers["ETag"]).to be_present
      expect(response.headers.to_h.values.join(" ")).not_to include(api_key)
      expect(response.body.b).not_to include(api_key.b)

      # Second fetch hits the PostgreSQL cache without calling Geoapify again.
      etag = response.headers["ETag"]
      get preview["url"]
      expect(response).to have_http_status(:ok)
      expect(response.body.b).to eq(valid_jpeg)
      expect(stub).to have_been_requested.once

      # Matching If-None-Match returns 304 Not Modified.
      get preview["url"], headers: { "If-None-Match" => etag }
      expect(response).to have_http_status(:not_modified)
      expect(stub).to have_been_requested.once
    end

    it "serves a shorter non-immutable Cache-Control when requested without a matching version token" do
      with_map_preview_env
      stub_request(:get, /maps\.geoapify\.com/)
        .to_return(status: 200, body: valid_jpeg, headers: { "Content-Type" => "image/jpeg" })

      get "/api/v1/events/#{event.slug}/map_preview"
      expect(response).to have_http_status(:ok)
      expect(response.headers["Cache-Control"]).to include("public", "max-age=300")
      expect(response.headers["Cache-Control"]).not_to include("immutable")
    end

    it "produces a new preview URL and image when event coordinates change" do
      with_map_preview_env
      stub_request(:get, "https://maps.geoapify.com/v1/staticmap")
        .with(query: hash_including("center" => "lonlat:144.80654,13.51432"))
        .to_return(status: 200, body: valid_jpeg, headers: { "Content-Type" => "image/jpeg" })
      stub_request(:get, "https://maps.geoapify.com/v1/staticmap")
        .with(query: hash_including("center" => "lonlat:144.7501,13.4765"))
        .to_return(status: 200, body: updated_jpeg, headers: { "Content-Type" => "image/jpeg" })

      get "/api/v1/events/#{event.slug}"
      first_url = response.parsed_body.dig("map_preview", "url")
      get first_url
      expect(response.body.b).to eq(valid_jpeg)

      event.update!(latitude: 13.476500, longitude: 144.750100)

      get "/api/v1/events/#{event.slug}"
      second_url = response.parsed_body.dig("map_preview", "url")
      expect(second_url).not_to eq(first_url)

      get second_url
      expect(response).to have_http_status(:ok)
      expect(response.body.b).to eq(updated_jpeg)
    end

    it "withholds map_preview and returns 404 for hidden/TBA/Online locations, missing coords, and draft events" do
      with_map_preview_env

      tba_event = create(:event, :published, organization: organization, organizer_profile: profile,
        venue: venue, latitude: 13.514321, longitude: 144.806543)
      tba_event.update!(venue_name: "TBA")

      no_coords_event = create(:event, :published, organization: organization, organizer_profile: profile,
        venue: nil, venue_name: "Chamorro Village", latitude: nil, longitude: nil)

      draft_event = create(:event, status: :draft, organization: organization, organizer_profile: profile,
        venue: venue, latitude: 13.514321, longitude: 144.806543)

      [tba_event, no_coords_event].each do |target|
        get "/api/v1/events/#{target.slug}"
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body["map_preview"]).to be_nil

        get "/api/v1/events/#{target.slug}/map_preview"
        expect(response).to have_http_status(:not_found)
      end

      get "/api/v1/events/#{draft_event.slug}/map_preview"
      expect(response).to have_http_status(:not_found)
      expect(WebMock).not_to have_requested(:any, /geoapify/)
    end

    it "degrades gracefully with 503 and no-store when Geoapify errors or times out" do
      with_map_preview_env
      stub_request(:get, /maps\.geoapify\.com/).to_timeout

      get "/api/v1/events/#{event.slug}/map_preview"
      expect(response).to have_http_status(:service_unavailable)
      expect(response.headers["Cache-Control"]).to include("no-store")
      expect(response.body).not_to include(api_key)
    end

    it "throttles GET /api/v1/events/:slug/map_preview via Rack::Attack across path variants" do
      freeze_time do
        allow(ENV).to receive(:[]).and_call_original
        allow(ENV).to receive(:[]).with("RACK_ATTACK_MAP_PREVIEW_PER_IP_1M").and_return("3")

        app = Rack::Attack.new(->(_env) { [200, {}, []] })
        paths = [
          "/api/v1/events/#{event.slug}/map_preview",
          "/api/v1/events/#{event.slug}/map_preview.jpg",
          "//api/v1/events/#{event.slug}/map_preview/"
        ]

        3.times do |i|
          env = Rack::MockRequest.env_for(paths[i], method: "GET", "REMOTE_ADDR" => "203.0.113.55")
          env["PATH_INFO"] = paths[i]
          expect(app.call(env).first).to eq(200)
        end

        over = Rack::MockRequest.env_for("/api/v1/events/#{event.slug}/map_preview", method: "GET", "REMOTE_ADDR" => "203.0.113.55")
        expect(app.call(over).first).to eq(429)
      end
    end
  end
end

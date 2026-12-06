# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Partner landings Rack::Attack throttling", type: :request do
  let(:rack_app) { Rack::Attack.new(->(_env) { [200, {}, []] }) }

  def with_env(overrides)
    originals = overrides.keys.index_with { |key| ENV[key] }
    overrides.each do |key, value|
      value.nil? ? ENV.delete(key) : ENV[key] = value
    end
    yield
  ensure
    originals.each do |key, value|
      value.nil? ? ENV.delete(key) : ENV[key] = value
    end
  end

  def post_rack(path, ip:)
    env = Rack::MockRequest.env_for("http://example.test#{path}", method: "POST", "REMOTE_ADDR" => ip)
    expect(env.fetch("PATH_INFO")).to eq(path)
    status, headers, body = rack_app.call(env)
    [status, headers, body, env["rack.attack.throttle_data"]]
  end

  it "throttles repeated POST /api/v1/partner_landings requests after the first succeeds" do
    profile = create(:organizer_profile)
    event = create(:event, :published, organizer_profile: profile, timezone: "Pacific/Guam")
    create(:ticket_type, event: event, price_cents: 2500, quantity_available: 50)
    promoter = create(:promoter, event: event, code: "THROTTLE1", active: true)
    payload = { event_id: event.id, referral_code: promoter.code, anonymous_id: "visitor_throttle_1234567890" }

    with_env("RACK_ATTACK_MARKETPLACE_LANDING_PER_IP_1M" => "1", "RACK_ATTACK_REQ_PER_IP_5M" => "1000") do
      post "/api/v1/partner_landings", params: payload, headers: { "REMOTE_ADDR" => "203.0.113.91" }, as: :json
      expect(response).to have_http_status(:created), response.body
      expect(response.parsed_body).to include("valid" => true, "referral_code" => "THROTTLE1", "recorded" => true)

      post "/api/v1/partner_landings", params: payload, headers: { "REMOTE_ADDR" => "203.0.113.91" }, as: :json
      expect(response).to have_http_status(:too_many_requests)
      expect(response.headers["Retry-After"].to_i).to be > 0
    end
  end

  it "enforces marketplace-landing/ip across canonical, repeated-slash .json, and trailing-slash variants" do
    with_env("RACK_ATTACK_MARKETPLACE_LANDING_PER_IP_1M" => "1", "RACK_ATTACK_REQ_PER_IP_5M" => "1000") do
      [
        ["203.0.113.92", "/api/v1/partner_landings"],
        ["203.0.113.93", "//api//v1/partner_landings.json"],
        ["203.0.113.94", "/api/v1/partner_landings/"]
      ].each do |ip, second_path|
        first_status, _headers, _body, first_counters = post_rack("/api/v1/partner_landings", ip: ip)
        expect(first_status).to eq(200)
        expect(first_counters).to include("marketplace-landing/ip" => hash_including(count: 1))

        second_status, second_headers, _body, _counters = post_rack(second_path, ip: ip)
        expect(second_status).to eq(429)
        expect(second_headers.fetch("Retry-After").to_i).to be > 0
      end
    end
  end

  it "does not raise ArgumentError on invalid percent-encoded bytes in the request path" do
    throttle = Rack::Attack.throttles.fetch("marketplace-landing/ip")
    ["/api/v1/partner_landings/%FF", "/api/v1/partner_landings%FF"].each do |path|
      req = Rack::Attack::Request.new(
        Rack::MockRequest.env_for("http://example.test#{path}", method: "POST", "REMOTE_ADDR" => "203.0.113.95")
      )
      expect { throttle.block.call(req) }.not_to raise_error
      expect(throttle.block.call(req)).to be_nil
    end
  end
end

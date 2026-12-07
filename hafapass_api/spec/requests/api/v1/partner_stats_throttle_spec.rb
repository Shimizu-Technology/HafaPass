# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Partner stats lookup throttles", type: :request do
  let(:event) { create(:event, :published) }
  let(:ticket_type) { create(:ticket_type, event: event) }
  let(:promoter) { create(:promoter, event: event) }
  let!(:link) { create(:partner_stats_link, promoter: promoter, event: event) }

  before do
    allow(ClerkIdentity).to receive(:verified_email_addresses).and_return([])
    Rack::Attack.reset!
    Rack::Attack.cache.store.clear rescue nil # rubocop:disable Style/RescueModifier
  end

  def lookup(credential, ip: "1.2.3.4")
    post "/api/v1/partner_stats/lookup",
      params: { credential: credential }.to_json,
      headers: { "CONTENT_TYPE" => "application/json", "REMOTE_ADDR" => ip }
  end

  it "throttles by IP after the configured limit" do
    limit = ENV.fetch("RACK_ATTACK_PARTNER_STATS_PER_IP_10M", 60).to_i
    limit.times { |i| lookup("token-#{i}", ip: "10.0.0.1") }
    lookup("final", ip: "10.0.0.1")
    expect(response).to have_http_status(:too_many_requests)
  end

  it "throttles by token digest independently of IP" do
    limit = ENV.fetch("RACK_ATTACK_PARTNER_STATS_PER_TOKEN_10M", 20).to_i
    token = link.raw_token
    limit.times { |i| lookup(token, ip: "10.0.#{i}.1") }
    lookup(token, ip: "10.0.99.1")
    expect(response).to have_http_status(:too_many_requests)
  end

  it "does not apply token throttle for blank credential" do
    21.times { lookup("", ip: "10.0.0.2") }
    expect(response).to have_http_status(:unauthorized)
  end
end

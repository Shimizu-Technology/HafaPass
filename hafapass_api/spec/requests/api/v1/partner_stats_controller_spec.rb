# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Public partner stats lookup", type: :request do
  let(:profile) { create(:organizer_profile) }
  let(:event) { create(:event, :published, organizer_profile: profile, timezone: "Pacific/Guam") }
  let(:ticket_type) { create(:ticket_type, event: event, price_cents: 2500, quantity_available: 100) }
  let(:promoter) { create(:promoter, event: event, name: "Alpha", code: "ALPHA", commission_bps: 1000) }
  let(:link) { create(:partner_stats_link, promoter: promoter, event: event) }

  def lookup(credential)
    post "/api/v1/partner_stats/lookup", params: { credential: credential }, as: :json
  end

  describe "valid credential" do
    before do
      order = create(:order, event: event, status: :completed, completed_at: 1.day.ago,
        subtotal_cents: 2500, service_fee_cents: 0, total_cents: 2500)
      ReferralAttribution.create!(order: order, promoter: promoter, code_snapshot: "ALPHA", attributed_at: order.created_at)
      create(:order_item, order: order, ticket_type: ticket_type, unit_price_cents: 2500, fee_cents: 0)
      create(:ticket, order: order, ticket_type: ticket_type, event: event)
      PromoterCommissionEntry.create!(promoter: promoter, order: order, kind: :earned,
        amount_cents: 250, currency: "usd", idempotency_key: "spec:earn:1", occurred_at: Time.current)
    end

    it "returns aggregate data" do
      lookup(link.raw_token)
      expect(response).to have_http_status(:ok)
      body = response.parsed_body
      expect(body["partner"]["name"]).to eq("Alpha")
      expect(body["partner"]["code"]).to eq("ALPHA")
      expect(body["totals"]["sales"]).to eq(1)
      expect(body["totals"]["gross_charged_cents"]).to eq(2500)
      expect(body["totals"]["commission"]["booked_cents"]).to eq(250)
      expect(body["expires_at"]).to be_present
    end

    it "includes no order IDs, buyer names/emails, or payment IDs" do
      lookup(link.raw_token)
      body = response.body
      expect(body).not_to include("order_id")
      expect(body).not_to include("buyer_email")
      expect(body).not_to include("buyer_name")
      expect(body).not_to include("payment_id")
      expect(body).not_to include("attendee")
    end

    it "sets Cache-Control: private, no-store" do
      lookup(link.raw_token)
      expect(response.headers["Cache-Control"]).to include("private")
      expect(response.headers["Cache-Control"]).to include("no-store")
    end

    it "sets Referrer-Policy: no-referrer" do
      lookup(link.raw_token)
      expect(response.headers["Referrer-Policy"]).to eq("no-referrer")
    end

    it "includes visits, sales and refund date breakdowns without partner_id" do
      lookup(link.raw_token)
      body = response.parsed_body
      %w[visits_by_date sales_by_completion_date refunds_by_refund_date].each do |key|
        rows = body[key]
        expect(rows).to be_an(Array)
        rows.each { |row| expect(row).not_to have_key("partner_id") }
      end
    end
  end

  describe "credential rejection" do
    it "rejects expired link" do
      link.update_columns(expires_at: 1.day.ago)
      lookup(link.raw_token)
      expect(response).to have_http_status(:unauthorized)
      expect(response.parsed_body["error"]).to eq("invalid_credential")
    end

    it "rejects revoked link" do
      link.update!(revoked_at: Time.current, revoked_by_user: create(:user))
      lookup(link.raw_token)
      expect(response).to have_http_status(:unauthorized)
      expect(response.parsed_body["error"]).to eq("invalid_credential")
    end

    it "rejects rotated (old) credential" do
      old_token = link.raw_token
      link.revoke!(user: create(:user))
      create(:partner_stats_link, promoter: promoter, event: event)
      lookup(old_token)
      expect(response).to have_http_status(:unauthorized)
    end

    it "rejects blank credential" do
      lookup("")
      expect(response).to have_http_status(:unauthorized)
      expect(response.parsed_body["error"]).to eq("invalid_credential")
    end

    it "rejects missing credential" do
      post "/api/v1/partner_stats/lookup", params: {}, as: :json
      expect(response).to have_http_status(:unauthorized)
    end

    it "rejects malformed credential" do
      lookup("not-a-real-token-at-all")
      expect(response).to have_http_status(:unauthorized)
      expect(response.parsed_body["error"]).to eq("invalid_credential")
    end

    it "rejects wrong-purpose credential (fabricated token from different HMAC)" do
      fake_message = "waiver-link:v1:t999:a1:g0:#{SecureRandom.hex(16)}"
      fake_key = Rails.application.key_generator.generate_key("waiver_signing_link_v1:v1", 32)
      wrong_token = Base64.urlsafe_encode64(OpenSSL::HMAC.digest("SHA256", fake_key, fake_message), padding: false)
      lookup(wrong_token)
      expect(response).to have_http_status(:unauthorized)
      expect(response.parsed_body["error"]).to eq("invalid_credential")
    end
  end

  describe "request validation" do
    it "rejects credential passed as a query parameter (must be in JSON body only)" do
      post "/api/v1/partner_stats/lookup?credential=#{link.raw_token}",
        headers: { "Content-Type" => "application/json" }, params: "{}"
      expect(response).to have_http_status(:bad_request)
      expect(response.parsed_body["error"]).to eq("invalid_credential")
    end

    it "rejects request bodies larger than 16 KB" do
      post "/api/v1/partner_stats/lookup",
        params: { credential: "a" * 20_000 }, as: :json
      expect(response).to have_http_status(:content_too_large)
    end

    it "rejects form-encoded body (must be JSON content-type)" do
      post "/api/v1/partner_stats/lookup",
        params: "credential=#{link.raw_token}",
        headers: { "Content-Type" => "application/x-www-form-urlencoded" }
      expect(response).to have_http_status(:bad_request)
      expect(response.parsed_body["error"]).to eq("invalid_credential")
    end
  end

  describe "uniform error body" do
    it "returns the same shape for all rejection reasons" do
      expired_link = create(:partner_stats_link, promoter: promoter, event: event, expires_at: 1.day.ago)
      tokens = {
        expired: expired_link.raw_token,
        malformed: "garbage-token-data",
        blank: ""
      }
      tokens.each do |label, token|
        lookup(token)
        expect(response).to have_http_status(:unauthorized), "#{label} should be 401"
        expect(response.parsed_body).to have_key("error"), "#{label} should have error key"
      end
    end
  end
end

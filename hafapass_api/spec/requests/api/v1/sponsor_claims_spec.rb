# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Sponsor Claims API", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:event) { create(:event, :published, max_capacity: 50) }
  let(:organization) { event.organization }
  let(:type) { create(:ticket_type, event: event, name: "GA", price_cents: 5000, quantity_available: 20) }
  let(:sponsor) { organization.sponsors.create!(name: "Acme Corp") }
  let(:actor) { create(:user) }
  let(:package) do
    organization.sponsor_packages.create!(name: "Acme Pkg", sponsor: sponsor, event: event,
      claim_deadline_at: 3.days.from_now.change(usec: 0))
  end

  before do
    create(:organization_membership, organization: organization, user: actor, role: :manager)
    allow(Sponsors::PackageManager).to receive(:linking_enabled?).and_return(true)
    allow(LaunchCapabilities).to receive(:enabled?).and_call_original
    allow(LaunchCapabilities).to receive(:enabled?).with(:sponsor_public_claims, anything).and_return(true)
  end

  def hold_for(ticket_type = type, quantity: 10)
    hold = ticket_type.inventory_allocations.build
    InventoryAllocationManager.new(hold).save!(name: "Sponsor block", quantity: quantity, purpose: "sponsor")
    hold
  end

  def setup_package!
    hold = hold_for
    mgr = Sponsors::PackageManager.new(SponsorPackage.find(package.id), actor: actor)
    mgr.link!(hold)
    mgr.open!
    link = Sponsors::ClaimLinkManager.create!(SponsorPackage.find(package.id), actor: actor)
    [hold, link]
  end

  describe "POST /api/v1/sponsor_claims/lookup" do
    it "returns available lines for a valid token" do
      hold, link = setup_package!

      post "/api/v1/sponsor_claims/lookup", params: { token: link.raw_token }, as: :json

      expect(response).to have_http_status(:ok)
      body = response.parsed_body
      expect(body["package"]["name"]).to eq("Acme Pkg")
      expect(body["lines"].size).to eq(1)
      expect(body["lines"].first["allocation_id"]).to eq(hold.id)
    end

    it "returns no-store cache header" do
      _hold, link = setup_package!

      post "/api/v1/sponsor_claims/lookup", params: { token: link.raw_token }, as: :json

      expect(response.headers["Cache-Control"]).to include("no-store")
    end

    it "rejects invalid tokens" do
      post "/api/v1/sponsor_claims/lookup", params: { token: "bogus" }, as: :json

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to include("not valid")
    end

    it "rejects expired links" do
      _hold, link = setup_package!
      link.update_columns(expires_at: 1.hour.ago)

      post "/api/v1/sponsor_claims/lookup", params: { token: link.raw_token }, as: :json

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to include("expired")
    end
  end

  describe "POST /api/v1/sponsor_claims" do
    it "creates orders and returns a blind receipt" do
      hold, link = setup_package!

      post "/api/v1/sponsor_claims", params: {
        token: link.raw_token,
        idempotency_key: "claim-1",
        recipients: [
          { name: "Ana Cruz", email: "ana@test.com", lines: [{ allocation_id: hold.id, quantity: 2 }] }
        ]
      }, as: :json

      expect(response).to have_http_status(:created)
      body = response.parsed_body
      expect(body["replayed"]).to be(false)
      expect(body["receipt"].size).to eq(1)
      expect(body["receipt"].first["ticket_count"]).to eq(2)

      expect(Order.where(source: "sponsor_claim").count).to eq(1)
    end

    it "replays the same request" do
      hold, link = setup_package!
      params = {
        token: link.raw_token,
        idempotency_key: "claim-1",
        recipients: [
          { name: "Ana Cruz", email: "ana@test.com", lines: [{ allocation_id: hold.id, quantity: 2 }] }
        ]
      }

      post "/api/v1/sponsor_claims", params: params, as: :json
      expect(response).to have_http_status(:created)

      post "/api/v1/sponsor_claims", params: params, as: :json
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["replayed"]).to be(true)
    end

    it "conflicts on same key with different payload" do
      hold, link = setup_package!

      post "/api/v1/sponsor_claims", params: {
        token: link.raw_token,
        idempotency_key: "claim-1",
        recipients: [{ name: "Ana", email: "ana@test.com", lines: [{ allocation_id: hold.id, quantity: 2 }] }]
      }, as: :json
      expect(response).to have_http_status(:created)

      post "/api/v1/sponsor_claims", params: {
        token: link.raw_token,
        idempotency_key: "claim-1",
        recipients: [{ name: "Ben", email: "ben@test.com", lines: [{ allocation_id: hold.id, quantity: 1 }] }]
      }, as: :json
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["error"]).to include("different details")
      expect(response.parsed_body["code"]).to eq("claim_conflict")
    end

    it "does not require authentication" do
      hold, link = setup_package!

      post "/api/v1/sponsor_claims", params: {
        token: link.raw_token,
        idempotency_key: "claim-1",
        recipients: [{ name: "Ana", email: "ana@test.com", lines: [{ allocation_id: hold.id, quantity: 1 }] }]
      }, as: :json

      expect(response).to have_http_status(:created)
    end

    it "returns Referrer-Policy no-referrer" do
      hold, link = setup_package!

      post "/api/v1/sponsor_claims", params: {
        token: link.raw_token,
        idempotency_key: "claim-1",
        recipients: [{ name: "Ana", email: "ana@test.com", lines: [{ allocation_id: hold.id, quantity: 1 }] }]
      }, as: :json

      expect(response.headers["Referrer-Policy"]).to eq("no-referrer")
    end

    it "validates non-object recipient elements with 422" do
      _hold, link = setup_package!

      post "/api/v1/sponsor_claims", params: {
        token: link.raw_token,
        idempotency_key: "claim-1",
        recipients: ["not-an-object"]
      }, as: :json

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to include("must be an object")
    end

    it "rejects claims after policy switch off" do
      hold, link = setup_package!
      allow(LaunchCapabilities).to receive(:enabled?).with(:sponsor_public_claims, anything).and_return(false)

      post "/api/v1/sponsor_claims", params: {
        token: link.raw_token,
        idempotency_key: "claim-1",
        recipients: [{ name: "Ana", email: "ana@test.com", lines: [{ allocation_id: hold.id, quantity: 1 }] }]
      }, as: :json

      expect(response).to have_http_status(:unprocessable_entity)
    end
  end
end

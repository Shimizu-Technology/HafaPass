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

    it "returns 422 validation JSON for malformed array age_acknowledgement" do
      hold, link = setup_package!

      post "/api/v1/sponsor_claims", params: {
        token: link.raw_token,
        idempotency_key: "claim-malformed-age",
        recipients: [{ name: "Ana", email: "ana@test.com", lines: [{ allocation_id: hold.id, quantity: 1 }] }],
        age_acknowledgement: []
      }, as: :json

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("invalid_age_acknowledgement")
    end

    it "returns 422 validation JSON for CheckoutError from invalid age scope entry" do
      event.update!(age_restriction: :twenty_one_plus)
      hold, link = setup_package!

      post "/api/v1/sponsor_claims", params: {
        token: link.raw_token,
        idempotency_key: "claim-missing-disclosure",
        recipients: [{ name: "Ana", email: "ana@test.com", lines: [{ allocation_id: hold.id, quantity: 1 }] }],
        age_acknowledgement: {
          confirmed: true,
          scope: [{ selling_ticket_type_id: type.id, admission_event_id: event.id, min_age: 21, rule_version: 1 }]
        }
      }, as: :json

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to include("disclosure_version")
      expect(response.parsed_body["attempt_not_issued"]).to be(true)
    end

    it "sets attempt_not_issued: true on confirmed non-issued refusals (insufficient stock, invalid age ack, refresh required)" do
      hold, link = setup_package!

      post "/api/v1/sponsor_claims", params: {
        token: link.raw_token,
        idempotency_key: "claim-not-enough",
        recipients: [{ name: "Ana", email: "ana@test.com", lines: [{ allocation_id: hold.id, quantity: 10 }] },
                     { name: "Ben", email: "ben@test.com", lines: [{ allocation_id: hold.id, quantity: 5 }] }]
      }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["attempt_not_issued"]).to be(true)

      post "/api/v1/sponsor_claims", params: {
        token: link.raw_token,
        idempotency_key: "claim-bad-ack",
        recipients: [{ name: "Ana", email: "ana@test.com", lines: [{ allocation_id: hold.id, quantity: 1 }] }],
        age_acknowledgement: []
      }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("invalid_age_acknowledgement")
      expect(response.parsed_body["attempt_not_issued"]).to be_nil
    end

    it "resolves a committed claim on reload via lookup with idempotency_key and fences unseen keys" do
      hold, link = setup_package!

      # 1. Claim commits (no email sent to sponsor submitter)
      post "/api/v1/sponsor_claims", params: {
        token: link.raw_token,
        idempotency_key: "reload-committed-key",
        recipients: [{ name: "Ana Cruz", email: "ana@test.com", lines: [{ allocation_id: hold.id, quantity: 2 }] }]
      }, as: :json
      expect(response).to have_http_status(:created)
      original_receipt = response.parsed_body["receipt"]

      # Reload calls lookup with non-PII idempotency_key -> resolves blind receipt directly
      post "/api/v1/sponsor_claims/lookup", params: {
        token: link.raw_token,
        idempotency_key: "reload-committed-key"
      }, as: :json
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["pending_attempt"]).to eq({
        "status" => "completed",
        "receipt" => original_receipt
      })
      expect(response.body).not_to include("Ana Cruz")
      expect(response.body).not_to include("ana@test.com")

      # 2. Reload for an unseen key inserts a rejected tombstone -> delayed original request is fenced
      post "/api/v1/sponsor_claims/lookup", params: {
        token: link.raw_token,
        idempotency_key: "reload-unseen-key"
      }, as: :json
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["pending_attempt"]).to eq({ "status" => "not_issued" })

      post "/api/v1/sponsor_claims", params: {
        token: link.raw_token,
        idempotency_key: "reload-unseen-key",
        recipients: [{ name: "Ben", email: "ben@test.com", lines: [{ allocation_id: hold.id, quantity: 1 }] }]
      }, as: :json
      expect(response).to have_http_status(:conflict)
      expect(Order.where(source: "sponsor_claim").count).to eq(1)
    end

    it "rejects organizer reveal_claim_link when sponsor_public_claims policy is switched off" do
      _hold, _link = setup_package!
      manager_headers = auth_headers(actor).merge("X-Organization-Id" => organization.id.to_s)

      allow(LaunchCapabilities).to receive(:enabled?).with(:sponsor_public_claims, anything).and_return(false)

      get "/api/v1/organizer/sponsor_packages/#{package.id}/claim_link", headers: manager_headers
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to include("Public sponsor claims are currently disabled")
    end

    it "omits attempt_not_issued on policy-off or expired-link replay after commit, and replays once restored" do
      hold, link = setup_package!
      claim_params = {
        token: link.raw_token,
        idempotency_key: "claim-ambiguous-replay",
        recipients: [{ name: "Ana Cruz", email: "ana@test.com", lines: [{ allocation_id: hold.id, quantity: 1 }] }]
      }

      # Original claim commits (simulating client losing response)
      post "/api/v1/sponsor_claims", params: claim_params, as: :json
      expect(response).to have_http_status(:created)
      original_receipt = response.parsed_body["receipt"]

      # Policy switched off before replay: must refuse WITHOUT attempt_not_issued: true
      allow(LaunchCapabilities).to receive(:enabled?).with(:sponsor_public_claims, anything).and_return(false)
      post "/api/v1/sponsor_claims", params: claim_params, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["attempt_not_issued"]).to be_nil

      # Policy restored -> same-key replay succeeds with original receipt and no extra orders
      allow(LaunchCapabilities).to receive(:enabled?).with(:sponsor_public_claims, anything).and_return(true)
      post "/api/v1/sponsor_claims", params: claim_params, as: :json
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["replayed"]).to be(true)
      expect(response.parsed_body["receipt"]).to eq(original_receipt)
      expect(Order.where(source: "sponsor_claim").count).to eq(1)

      # Link expired before replay: must refuse WITHOUT attempt_not_issued: true
      link.update_columns(expires_at: 1.hour.ago)
      post "/api/v1/sponsor_claims", params: claim_params, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["attempt_not_issued"]).to be_nil

      # Deadline/link extended -> same-key replay succeeds with original receipt
      link.update_columns(expires_at: 3.days.from_now)
      post "/api/v1/sponsor_claims", params: claim_params, as: :json
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["replayed"]).to be(true)
      expect(response.parsed_body["receipt"]).to eq(original_receipt)
      expect(Order.where(source: "sponsor_claim").count).to eq(1)
    end
  end

  describe "organizer attendee detail authorization for sponsor-claim orders" do
    it "hides recipient name and email without view_attendees and exposes them with view_attendees" do
      hold, link = setup_package!

      post "/api/v1/sponsor_claims", params: {
        token: link.raw_token,
        idempotency_key: "claim-authz-1",
        recipients: [{ name: "Ana Cruz", email: "ana@test.com", lines: [{ allocation_id: hold.id, quantity: 1 }] }]
      }, as: :json
      expect(response).to have_http_status(:created)

      finance_user = create(:user)
      create(:organization_membership, organization: organization, user: finance_user, role: :finance)
      finance_headers = auth_headers(finance_user).merge("X-Organization-Id" => organization.id.to_s)

      get "/api/v1/organizer/events/#{event.id}/attendees", params: { view: "orders" }, headers: finance_headers
      expect(response).to have_http_status(:ok)
      finance_row = response.parsed_body.fetch("attendees").sole
      expect(finance_row).not_to have_key("attendee_name")
      expect(finance_row).not_to have_key("attendee_email")

      manager_headers = auth_headers(actor).merge("X-Organization-Id" => organization.id.to_s)
      get "/api/v1/organizer/events/#{event.id}/attendees", params: { view: "orders" }, headers: manager_headers
      expect(response).to have_http_status(:ok)
      manager_row = response.parsed_body.fetch("attendees").sole
      expect(manager_row["attendee_name"]).to eq("Ana Cruz")
      expect(manager_row["attendee_email"]).to eq("ana@test.com")
    end
  end
end

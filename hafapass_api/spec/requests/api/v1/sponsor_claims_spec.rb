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

    it "rejects completed recovery lookup with 422 when link is invalidated or expires concurrently" do
      hold, link = setup_package!

      post "/api/v1/sponsor_claims", params: {
        token: link.raw_token,
        idempotency_key: "req-recovery-race",
        recipients: [{ name: "Ana Cruz", email: "ana@test.com", lines: [{ allocation_id: hold.id, quantity: 1 }] }]
      }, as: :json
      expect(response).to have_http_status(:created)

      allow(Sponsors::ClaimService).to receive(:resolve_existing_pending_attempt).and_wrap_original do |orig, c, pkg, l|
        SponsorClaimLink.where(id: l.id).update_all(revoked_at: Time.current)
        orig.call(c, pkg, l)
      end

      post "/api/v1/sponsor_claims/lookup", params: {
        token: link.raw_token,
        idempotency_key: "req-recovery-race"
      }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["pending_attempt"]).to be_nil
      expect(response.parsed_body["error"]).to match(/revoked/)
    end

    it "omits attempt_not_issued on transient waiver-unavailable checkout failures and retries cleanly" do
      create(:event_waiver, event: event, required: true, active: true)
      hold, link = setup_package!
      claim_params = {
        token: link.raw_token,
        idempotency_key: "req-waiver-transient",
        recipients: [{ name: "Ana Cruz", email: "ana@test.com", lines: [{ allocation_id: hold.id, quantity: 1 }] }]
      }

      allow(WaiverSigningLink).to receive(:configured?).and_return(false)
      post "/api/v1/sponsor_claims", params: claim_params, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to include("temporarily unavailable")
      expect(response.parsed_body["attempt_not_issued"]).to be_nil

      allow(WaiverSigningLink).to receive(:configured?).and_return(true)
      post "/api/v1/sponsor_claims", params: claim_params, as: :json
      expect(response).to have_http_status(:created)
      expect(Order.where(source: "sponsor_claim").count).to eq(1)
    end

    it "includes availability_changed code on stock/hold refusals and omits attempt_not_issued on invalid credentials" do
      hold, link = setup_package!
      unlinked = hold_for(create(:ticket_type, event: event, name: "Other VIP", price_cents: 9000, quantity_available: 5), quantity: 5)

      post "/api/v1/sponsor_claims", params: {
        token: link.raw_token,
        idempotency_key: "req-unlinked-valid",
        recipients: [{ name: "Ana", email: "ana@test.com", lines: [{ allocation_id: unlinked.id, quantity: 1 }] }]
      }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["attempt_not_issued"]).to be(true)
      expect(response.parsed_body["code"]).to eq("availability_changed")

      # Revoke link and retry the already-rejected key -> credential error WITHOUT attempt_not_issued
      link.revoke!
      post "/api/v1/sponsor_claims", params: {
        token: link.raw_token,
        idempotency_key: "req-unlinked-valid",
        recipients: [{ name: "Ana", email: "ana@test.com", lines: [{ allocation_id: unlinked.id, quantity: 1 }] }]
      }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to include("revoked")
      expect(response.parsed_body["attempt_not_issued"]).to be_nil
    end
  end

  describe "Rack::Attack claim throttles" do
    around do |example|
      prev_enabled = Rack::Attack.enabled
      prev_store = Rack::Attack.cache.store
      memory_store = ActiveSupport::Cache::MemoryStore.new
      Rack::Attack.enabled = true
      Rack::Attack.cache.store = memory_store
      @throttle_store = memory_store
      example.run
    ensure
      Rack::Attack.cache.store = prev_store
      Rack::Attack.enabled = prev_enabled
    end

    def with_env(overrides)
      originals = overrides.keys.index_with { |k| ENV[k] }
      overrides.each { |k, v| v.nil? ? ENV.delete(k) : ENV[k] = v }
      yield
    ensure
      originals.each { |k, v| v.nil? ? ENV.delete(k) : ENV[k] = v }
    end

    it "throttles lookup by IP and by token digest ahead of tombstone creation without storing raw tokens" do
      _hold, link = setup_package!
      raw_token = link.raw_token

      with_env(
        "RACK_ATTACK_SPONSOR_CLAIM_LOOKUP_PER_IP_10M" => "2",
        "RACK_ATTACK_SPONSOR_CLAIM_LOOKUP_PER_TOKEN_10M" => "10"
      ) do
        2.times do |i|
          post "/api/v1/sponsor_claims/lookup",
            params: { token: raw_token, idempotency_key: "ip-tombstone-#{i}" },
            headers: { "REMOTE_ADDR" => "203.0.113.10" },
            as: :json
          expect(response).to have_http_status(:ok)
        end
        expect(SponsorClaim.count).to eq(2)

        # 3rd request from same IP is throttled at middleware BEFORE creating a tombstone
        post "/api/v1/sponsor_claims/lookup",
          params: { token: raw_token, idempotency_key: "ip-tombstone-blocked" },
          headers: { "REMOTE_ADDR" => "203.0.113.10" },
          as: :json
        expect(response).to have_http_status(:too_many_requests)
        expect(SponsorClaim.count).to eq(2)
      end

      @throttle_store.clear
      with_env(
        "RACK_ATTACK_SPONSOR_CLAIM_LOOKUP_PER_IP_10M" => "100",
        "RACK_ATTACK_SPONSOR_CLAIM_LOOKUP_PER_TOKEN_10M" => "2"
      ) do
        2.times do |i|
          post "/api/v1/sponsor_claims/lookup",
            params: { token: raw_token, idempotency_key: "tok-tombstone-#{i}" },
            headers: { "REMOTE_ADDR" => "203.0.113.#{20 + i}" },
            as: :json
          expect(response).to have_http_status(:ok)
        end
        expect(SponsorClaim.count).to eq(4)

        # 3rd request with same token from a fresh IP is throttled BEFORE creating a tombstone
        post "/api/v1/sponsor_claims/lookup",
          params: { token: raw_token, idempotency_key: "tok-tombstone-blocked" },
          headers: { "REMOTE_ADDR" => "203.0.113.99" },
          as: :json
        expect(response).to have_http_status(:too_many_requests)
        expect(SponsorClaim.count).to eq(4)

        # Cache keys must use SHA-256 digest and never contain the raw token
        cache_keys = @throttle_store.instance_variable_get(:@data).keys
        expect(cache_keys).to include(include(Digest::SHA256.hexdigest(raw_token)))
        expect(cache_keys.none? { |k| k.include?(raw_token) }).to be(true)
      end
    end

    it "throttles claim submission by IP and by token digest while preserving JSON body for controller" do
      hold, link = setup_package!
      raw_token = link.raw_token

      with_env(
        "RACK_ATTACK_SPONSOR_CLAIM_SUBMIT_PER_IP_10M" => "2",
        "RACK_ATTACK_SPONSOR_CLAIM_SUBMIT_PER_TOKEN_10M" => "10"
      ) do
        2.times do |i|
          post "/api/v1/sponsor_claims",
            params: {
              token: raw_token,
              idempotency_key: "submit-ip-#{i}",
              recipients: [{ name: "Guest #{i}", email: "guest#{i}@test.com", lines: [{ allocation_id: hold.id, quantity: 1 }] }]
            },
            headers: { "REMOTE_ADDR" => "198.51.100.10" },
            as: :json
          expect(response).to have_http_status(:created)
        end

        post "/api/v1/sponsor_claims",
          params: {
            token: raw_token,
            idempotency_key: "submit-ip-blocked",
            recipients: [{ name: "Guest 3", email: "guest3@test.com", lines: [{ allocation_id: hold.id, quantity: 1 }] }]
          },
          headers: { "REMOTE_ADDR" => "198.51.100.10" },
          as: :json
        expect(response).to have_http_status(:too_many_requests)
        expect(Order.where(source: "sponsor_claim").count).to eq(2)
      end

      @throttle_store.clear
      with_env(
        "RACK_ATTACK_SPONSOR_CLAIM_SUBMIT_PER_IP_10M" => "100",
        "RACK_ATTACK_SPONSOR_CLAIM_SUBMIT_PER_TOKEN_10M" => "1"
      ) do
        post "/api/v1/sponsor_claims",
          params: {
            token: raw_token,
            idempotency_key: "submit-tok-1",
            recipients: [{ name: "Guest 4", email: "guest4@test.com", lines: [{ allocation_id: hold.id, quantity: 1 }] }]
          },
          headers: { "REMOTE_ADDR" => "198.51.100.30" },
          as: :json
        expect(response).to have_http_status(:created)

        # Different IP, same token -> throttled at middleware
        post "/api/v1/sponsor_claims",
          params: {
            token: raw_token,
            idempotency_key: "submit-tok-2",
            recipients: [{ name: "Guest 5", email: "guest5@test.com", lines: [{ allocation_id: hold.id, quantity: 1 }] }]
          },
          headers: { "REMOTE_ADDR" => "198.51.100.31" },
          as: :json
        expect(response).to have_http_status(:too_many_requests)
        expect(Order.where(source: "sponsor_claim").count).to eq(3)
      end
    end

    it "enforces a body-only token contract so query-string tokens are rejected and never bypass per-token throttles" do
      hold, link = setup_package!
      raw_token = link.raw_token

      with_env(
        "RACK_ATTACK_SPONSOR_CLAIM_LOOKUP_PER_IP_10M" => "100",
        "RACK_ATTACK_SPONSOR_CLAIM_LOOKUP_PER_TOKEN_10M" => "1",
        "RACK_ATTACK_SPONSOR_CLAIM_SUBMIT_PER_IP_10M" => "100",
        "RACK_ATTACK_SPONSOR_CLAIM_SUBMIT_PER_TOKEN_10M" => "1"
      ) do
        # Exhaust lookup per-token budget with a legitimate body token
        post "/api/v1/sponsor_claims/lookup",
          params: { token: raw_token, idempotency_key: "q-body-ok" },
          headers: { "REMOTE_ADDR" => "203.0.113.40" },
          as: :json
        expect(response).to have_http_status(:ok)
        expect(SponsorClaim.count).to eq(1)

        # Query-string ?token=<valid> with missing body token is rejected without creating a tombstone
        post "/api/v1/sponsor_claims/lookup?token=#{CGI.escape(raw_token)}",
          params: { idempotency_key: "q-missing-body" },
          headers: { "REMOTE_ADDR" => "203.0.113.41" },
          as: :json
        expect(response).to have_http_status(:unprocessable_entity)
        expect(SponsorClaim.count).to eq(1)

        # Query-string ?token=<valid> with a different/invalid body token uses ONLY body token (never accepts query token)
        post "/api/v1/sponsor_claims/lookup?token=#{CGI.escape(raw_token)}",
          params: { token: "bogus-body-token", idempotency_key: "q-mismatch-body" },
          headers: { "REMOTE_ADDR" => "203.0.113.42" },
          as: :json
        expect(response).to have_http_status(:unprocessable_entity)
        expect(SponsorClaim.count).to eq(1)

        # Query-string ?token=<valid> on submit with missing or mismatched body token is also rejected
        post "/api/v1/sponsor_claims?token=#{CGI.escape(raw_token)}",
          params: {
            idempotency_key: "q-submit-missing",
            recipients: [{ name: "Ana", email: "ana@test.com", lines: [{ allocation_id: hold.id, quantity: 1 }] }]
          },
          headers: { "REMOTE_ADDR" => "203.0.113.43" },
          as: :json
        expect(response).to have_http_status(:unprocessable_entity)
        expect(SponsorClaim.count).to eq(1)

        post "/api/v1/sponsor_claims?token=#{CGI.escape(raw_token)}",
          params: {
            token: "bogus-submit-token",
            idempotency_key: "q-submit-mismatch",
            recipients: [{ name: "Ana", email: "ana@test.com", lines: [{ allocation_id: hold.id, quantity: 1 }] }]
          },
          headers: { "REMOTE_ADDR" => "203.0.113.44" },
          as: :json
        expect(response).to have_http_status(:unprocessable_entity)
        expect(SponsorClaim.count).to eq(1)
        expect(Order.where(source: "sponsor_claim").count).to eq(0)
      end
    end

    it "rejects oversized or malformed JSON bodies before controller writes and enforces per-token throttling above 1 MiB" do
      hold, link = setup_package!
      raw_token = link.raw_token

      with_env(
        "RACK_ATTACK_SPONSOR_CLAIM_LOOKUP_PER_IP_10M" => "100",
        "RACK_ATTACK_SPONSOR_CLAIM_LOOKUP_PER_TOKEN_10M" => "10",
        "RACK_ATTACK_SPONSOR_CLAIM_SUBMIT_PER_IP_10M" => "100",
        "RACK_ATTACK_SPONSOR_CLAIM_SUBMIT_PER_TOKEN_10M" => "1"
      ) do
        # 1. Oversized lookup body (> MAX_LOOKUP_BODY_BYTES) rejected with 413 BEFORE controller/tombstone write
        oversized_lookup = {
          token: raw_token,
          idempotency_key: "oversized-lookup-key",
          padding: "x" * (SponsorClaimBodyLimit::MAX_LOOKUP_BODY_BYTES + 256)
        }.to_json
        post "/api/v1/sponsor_claims/lookup",
          params: oversized_lookup,
          headers: { "CONTENT_TYPE" => "application/json", "REMOTE_ADDR" => "198.51.100.50" }
        expect(response).to have_http_status(:content_too_large)
        expect(SponsorClaim.count).to eq(0)

        # 2. Malformed JSON on lookup rejected with 400 BEFORE controller/tombstone write
        post "/api/v1/sponsor_claims/lookup",
          params: '{"token": "unterminated',
          headers: { "CONTENT_TYPE" => "application/json", "REMOTE_ADDR" => "198.51.100.51" }
        expect(response).to have_http_status(:bad_request)
        expect(SponsorClaim.count).to eq(0)

        # 3. Oversized submit body (> MAX_SUBMIT_BODY_BYTES) rejected with 413 BEFORE controller/claim write
        oversized_submit = "{\"token\":\"#{raw_token}\",\"idempotency_key\":\"oversized-submit\",\"padding\":\"#{'x' * SponsorClaimBodyLimit::MAX_SUBMIT_BODY_BYTES}\"}"
        post "/api/v1/sponsor_claims",
          params: oversized_submit,
          headers: { "CONTENT_TYPE" => "application/json", "REMOTE_ADDR" => "198.51.100.52" }
        expect(response).to have_http_status(:content_too_large)
        expect(SponsorClaim.count).to eq(0)
        expect(Order.where(source: "sponsor_claim").count).to eq(0)

        # 4. Malformed JSON on submit rejected with 400 BEFORE controller/claim write
        post "/api/v1/sponsor_claims",
          params: '["not", "an", "object"]',
          headers: { "CONTENT_TYPE" => "application/json", "REMOTE_ADDR" => "198.51.100.53" }
        expect(response).to have_http_status(:bad_request)
        expect(SponsorClaim.count).to eq(0)

        # 5. Valid large JSON submit (> 1 MiB, within 8 MiB ceiling) still consumes the per-token budget
        large_padding = "y" * (1_100_000)
        large_submit = {
          token: raw_token,
          idempotency_key: "large-valid-1",
          padding: large_padding,
          recipients: [{ name: "Ana", email: "ana@test.com", lines: [{ allocation_id: hold.id, quantity: 1 }] }]
        }.to_json
        post "/api/v1/sponsor_claims",
          params: large_submit,
          headers: { "CONTENT_TYPE" => "application/json", "REMOTE_ADDR" => "198.51.100.54" }
        expect(response).to have_http_status(:created)
        expect(SponsorClaim.count).to eq(1)

        # Second large submit from a different IP with the same token is throttled (429) — no >1 MiB bypass!
        large_submit_2 = {
          token: raw_token,
          idempotency_key: "large-valid-2",
          padding: large_padding,
          recipients: [{ name: "Ben", email: "ben@test.com", lines: [{ allocation_id: hold.id, quantity: 1 }] }]
        }.to_json
        post "/api/v1/sponsor_claims",
          params: large_submit_2,
          headers: { "CONTENT_TYPE" => "application/json", "REMOTE_ADDR" => "198.51.100.55" }
        expect(response).to have_http_status(:too_many_requests)
        expect(SponsorClaim.count).to eq(1)
        expect(Order.where(source: "sponsor_claim").count).to eq(1)
      end
    end

    it "applies JSON object validation, zero-byte 400 rejection, and per-token throttling across all Rails JSON MIME aliases" do
      hold, link = setup_package!
      raw_token = link.raw_token

      with_env(
        "RACK_ATTACK_SPONSOR_CLAIM_LOOKUP_PER_IP_10M" => "100",
        "RACK_ATTACK_SPONSOR_CLAIM_LOOKUP_PER_TOKEN_10M" => "1",
        "RACK_ATTACK_SPONSOR_CLAIM_SUBMIT_PER_IP_10M" => "100",
        "RACK_ATTACK_SPONSOR_CLAIM_SUBMIT_PER_TOKEN_10M" => "1"
      ) do
        # 1. Zero-byte JSON bodies return 400 Bad Request before controller / tombstone writes
        post "/api/v1/sponsor_claims/lookup",
          params: "",
          headers: { "CONTENT_TYPE" => "application/json", "REMOTE_ADDR" => "198.51.100.60" }
        expect(response).to have_http_status(:bad_request)
        expect(SponsorClaim.count).to eq(0)

        post "/api/v1/sponsor_claims",
          params: "",
          headers: { "CONTENT_TYPE" => "application/problem+json", "REMOTE_ADDR" => "198.51.100.61" }
        expect(response).to have_http_status(:bad_request)
        expect(SponsorClaim.count).to eq(0)

        # 2. Non-object JSON under Rails JSON alias (application/problem+json) returns 400 before controller
        post "/api/v1/sponsor_claims/lookup",
          params: '["not-an-object"]',
          headers: { "CONTENT_TYPE" => "application/problem+json", "REMOTE_ADDR" => "198.51.100.62" }
        expect(response).to have_http_status(:bad_request)
        expect(SponsorClaim.count).to eq(0)

        # 3. Valid JSON under application/problem+json consumes the per-token lookup budget (no alias bypass)
        post "/api/v1/sponsor_claims/lookup",
          params: { token: raw_token, idempotency_key: "problem-json-1" }.to_json,
          headers: { "CONTENT_TYPE" => "application/problem+json", "REMOTE_ADDR" => "198.51.100.63" }
        expect(response).to have_http_status(:ok)
        expect(SponsorClaim.count).to eq(1)

        post "/api/v1/sponsor_claims/lookup",
          params: { token: raw_token, idempotency_key: "problem-json-2" }.to_json,
          headers: { "CONTENT_TYPE" => "application/problem+json", "REMOTE_ADDR" => "198.51.100.64" }
        expect(response).to have_http_status(:too_many_requests)
        expect(SponsorClaim.count).to eq(1)

        # 4. Valid JSON submit under application/problem+json also consumes the per-token submit budget
        post "/api/v1/sponsor_claims",
          params: {
            token: raw_token,
            idempotency_key: "problem-submit-1",
            recipients: [{ name: "Ana", email: "ana@test.com", lines: [{ allocation_id: hold.id, quantity: 1 }] }]
          }.to_json,
          headers: { "CONTENT_TYPE" => "application/problem+json", "REMOTE_ADDR" => "198.51.100.65" }
        expect(response).to have_http_status(:created)
        expect(Order.where(source: "sponsor_claim").count).to eq(1)

        post "/api/v1/sponsor_claims",
          params: {
            token: raw_token,
            idempotency_key: "problem-submit-2",
            recipients: [{ name: "Ben", email: "ben@test.com", lines: [{ allocation_id: hold.id, quantity: 1 }] }]
          }.to_json,
          headers: { "CONTENT_TYPE" => "application/problem+json", "REMOTE_ADDR" => "198.51.100.66" }
        expect(response).to have_http_status(:too_many_requests)
        expect(Order.where(source: "sponsor_claim").count).to eq(1)
      end
    end

    it "returns JSON 400 Bad Request when Rack rejects a malformed form-encoded body with ParameterTypeError" do
      _hold, _link = setup_package!

      with_env(
        "RACK_ATTACK_SPONSOR_CLAIM_LOOKUP_PER_IP_10M" => "100",
        "RACK_ATTACK_SPONSOR_CLAIM_SUBMIT_PER_IP_10M" => "100"
      ) do
        post "/api/v1/sponsor_claims/lookup",
          params: "a=1&a[]=2",
          headers: { "CONTENT_TYPE" => "application/x-www-form-urlencoded", "REMOTE_ADDR" => "198.51.100.68" }
        expect(response).to have_http_status(:bad_request)
        expect(response.parsed_body).to eq({ "error" => "Invalid request body." })
        expect(response.headers["Cache-Control"]).to include("no-store")
        expect(response.headers["Referrer-Policy"]).to eq("no-referrer")
        expect(SponsorClaim.count).to eq(0)

        post "/api/v1/sponsor_claims",
          params: "a=1&a[]=2",
          headers: { "CONTENT_TYPE" => "application/x-www-form-urlencoded", "REMOTE_ADDR" => "198.51.100.69" }
        expect(response).to have_http_status(:bad_request)
        expect(response.parsed_body).to eq({ "error" => "Invalid request body." })
        expect(response.headers["Cache-Control"]).to include("no-store")
        expect(response.headers["Referrer-Policy"]).to eq("no-referrer")
        expect(SponsorClaim.count).to eq(0)
      end
    end

    it "counts malformed and oversized bodies against the IP budget and returns 429 without reading or parsing bodies once over IP limit" do
      _hold, link = setup_package!
      raw_token = link.raw_token

      counting_io_class = Class.new do
        attr_reader :read_count

        def initialize(payload)
          @io = StringIO.new(payload)
          @read_count = 0
        end

        def read(*args)
          @read_count += 1
          @io.read(*args)
        end

        def gets(*args)
          @read_count += 1
          @io.gets(*args)
        end

        def each(&block)
          @read_count += 1
          @io.each(&block)
        end

        def rewind
          @io.rewind
        end

        def size
          @io.size
        end
      end

      with_env(
        "RACK_ATTACK_SPONSOR_CLAIM_SUBMIT_PER_IP_10M" => "2",
        "RACK_ATTACK_SPONSOR_CLAIM_SUBMIT_PER_TOKEN_10M" => "100",
        "RACK_ATTACK_SPONSOR_CLAIM_LOOKUP_PER_IP_10M" => "2",
        "RACK_ATTACK_SPONSOR_CLAIM_LOOKUP_PER_TOKEN_10M" => "100"
      ) do
        # Submit: 1 malformed + 1 oversized consume the 2-request IP budget
        post "/api/v1/sponsor_claims",
          params: '{"token": "unterminated',
          headers: { "CONTENT_TYPE" => "application/json", "REMOTE_ADDR" => "198.51.100.70" }
        expect(response).to have_http_status(:bad_request)

        oversized_submit = "{\"token\":\"#{raw_token}\",\"padding\":\"#{'x' * SponsorClaimBodyLimit::MAX_SUBMIT_BODY_BYTES}\"}"
        post "/api/v1/sponsor_claims",
          params: oversized_submit,
          headers: { "CONTENT_TYPE" => "application/json", "REMOTE_ADDR" => "198.51.100.70" }
        expect(response).to have_http_status(:content_too_large)

        # 3rd request from the same IP hits 429 BEFORE reading rack.input or parsing JSON
        over_budget_submit_body = { token: raw_token, padding: "z" * 1_000_000 }.to_json
        over_budget_submit_io = counting_io_class.new(over_budget_submit_body)
        expect(SponsorClaimBodyLimit).not_to receive(:inspect_request!)
        expect(JSON).not_to receive(:parse)
        post "/api/v1/sponsor_claims",
          headers: { "CONTENT_TYPE" => "application/json", "REMOTE_ADDR" => "198.51.100.70" },
          env: { "rack.input" => over_budget_submit_io, "CONTENT_LENGTH" => over_budget_submit_body.bytesize.to_s }
        expect(response).to have_http_status(:too_many_requests)
        expect(over_budget_submit_io.read_count).to eq(0)

        # Lookup: 2 malformed requests consume the 2-request lookup IP budget; 3rd gets 429 without reading rack.input
        RSpec::Mocks.space.proxy_for(SponsorClaimBodyLimit).reset
        RSpec::Mocks.space.proxy_for(JSON).reset
        2.times do
          in_budget_lookup_body = '{"bad":'
          in_budget_lookup_io = counting_io_class.new(in_budget_lookup_body)
          post "/api/v1/sponsor_claims/lookup",
            headers: { "CONTENT_TYPE" => "application/json", "REMOTE_ADDR" => "198.51.100.71" },
            env: { "rack.input" => in_budget_lookup_io, "CONTENT_LENGTH" => in_budget_lookup_body.bytesize.to_s }
          expect(response).to have_http_status(:bad_request)
          expect(in_budget_lookup_io.read_count).to be > 0
        end

        over_budget_lookup_body = { token: raw_token }.to_json
        over_budget_lookup_io = counting_io_class.new(over_budget_lookup_body)
        expect(SponsorClaimBodyLimit).not_to receive(:inspect_request!)
        expect(JSON).not_to receive(:parse)
        post "/api/v1/sponsor_claims/lookup",
          headers: { "CONTENT_TYPE" => "application/json", "REMOTE_ADDR" => "198.51.100.71" },
          env: { "rack.input" => over_budget_lookup_io, "CONTENT_LENGTH" => over_budget_lookup_body.bytesize.to_s }
        expect(response).to have_http_status(:too_many_requests)
        expect(over_budget_lookup_io.read_count).to eq(0)
      end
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

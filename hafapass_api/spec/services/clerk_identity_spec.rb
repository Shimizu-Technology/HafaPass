require "rails_helper"

RSpec.describe ClerkIdentity do
  let(:response) do
    double(code: "200", body: {
      id: "user_recipient", email_addresses: [
        { email_address: "TEAM@example.com", verification: { status: "verified" } },
        { email_address: "unverified@example.com", verification: { status: "unverified" } }
      ]
    }.to_json)
  end
  let(:http) { instance_double(Net::HTTP) }

  before do
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("CLERK_SECRET_KEY").and_return("sk_test_identity_fixture")
    allow(ENV).to receive(:fetch).and_call_original
    allow(ENV).to receive(:fetch).with("CLERK_SECRET_KEY").and_return("sk_test_identity_fixture")
    allow(Net::HTTP).to receive(:start).and_yield(http)
    allow(http).to receive(:request).and_return(response)
  end

  it "uses the authenticated provider subject and only provider-verified addresses" do
    expect(described_class.verified_email_addresses("user_recipient")).to eq(["team@example.com"])
    expect(http).to have_received(:request).with(have_attributes(path: "/v1/users/user_recipient"))
  end

  it "keeps the default lookup timeout for identity checks outside sign-in" do
    described_class.profile("user_recipient")
    expect(Net::HTTP).to have_received(:start)
      .with("api.clerk.com", 443, hash_including(open_timeout: described_class::DEFAULT_TIMEOUT, read_timeout: described_class::DEFAULT_TIMEOUT))
  end

  it "fails closed when the response subject does not match" do
    expect(described_class.verified_email_addresses("user_other")).to eq([])
  end

  it "fails closed on outages, invalid JSON and missing configuration" do
    allow(http).to receive(:request).and_raise(Net::ReadTimeout)
    expect(described_class.verified_email_addresses("user_recipient")).to eq([])
    allow(http).to receive(:request).and_return(double(code: "200", body: "not json"))
    expect(described_class.verified_email_addresses("user_recipient")).to eq([])
    allow(ENV).to receive(:[]).with("CLERK_SECRET_KEY").and_return(nil)
    expect(described_class.verified_email_addresses("user_recipient")).to eq([])
  end

  it "distinguishes unavailable evidence from a successful empty verified-address list" do
    allow(http).to receive(:request).and_return(double(code: "200", body: {
      id: "user_recipient", email_addresses: []
    }.to_json))
    expect(described_class.verified_email_addresses("user_recipient", require_available: true)).to eq([])
    allow(http).to receive(:request).and_raise(Net::ReadTimeout)
    described_class.with_request_cache do
      expect(described_class.verified_email_addresses("user_recipient")).to eq([])
      expect { described_class.verified_email_addresses("user_recipient", require_available: true) }
        .to raise_error(described_class::LookupUnavailable)
    end
    expect(http).to have_received(:request).twice
  end

  it "requires available evidence for provider errors, malformed identities and missing credentials" do
    [double(code: "503", body: "unavailable"), double(code: "200", body: "invalid"),
      double(code: "200", body: { id: "another_user", email_addresses: [] }.to_json),
      double(code: "200", body: { id: "user_recipient" }.to_json)].each do |provider_response|
      allow(http).to receive(:request).and_return(provider_response)
      expect { described_class.verified_email_addresses("user_recipient", require_available: true) }
        .to raise_error(described_class::LookupUnavailable)
    end
    allow(ENV).to receive(:[]).with("CLERK_SECRET_KEY").and_return(nil)
    expect { described_class.verified_email_addresses("user_recipient", require_available: true) }
      .to raise_error(described_class::LookupUnavailable)
  end

  it "does not treat an editable contact email as verified ownership" do
    user = build(:user, clerk_id: "user_recipient", email: "unverified@example.com")
    expect(described_class.email_matches?(user: user, email: user.email)).to be(false)
    expect(described_class.email_matches?(user: user, email: "TEAM@example.com")).to be(true)
  end

  it "deduplicates within one request but refetches revoked identities on the next request" do
    described_class.with_request_cache do
      2.times { expect(described_class.verified_email_addresses("user_recipient")).to eq(["team@example.com"]) }
    end
    expect(http).to have_received(:request).once
    allow(http).to receive(:request).and_return(double(code: "200", body: {
      id: "user_recipient", email_addresses: []
    }.to_json))
    described_class.with_request_cache do
      expect(described_class.verified_email_addresses("user_recipient")).to eq([])
    end
    expect(http).to have_received(:request).twice
    expect(described_class::RequestCache.verified_emails).to be_nil
  end

  it "clears the request cache after an exception and never caches non-request calls" do
    expect {
      described_class.with_request_cache do
        described_class.verified_email_addresses("user_recipient")
        raise "request interrupted"
      end
    }.to raise_error("request interrupted")
    expect(described_class::RequestCache.verified_emails).to be_nil
    2.times { described_class.verified_email_addresses("user_recipient") }
    expect(http).to have_received(:request).exactly(3).times
  end
  it "uses the verified primary profile email and reuses the same current-request evidence" do
    allow(http).to receive(:request).and_return(double(code: "200", body: {
      id: "user_recipient", first_name: " Jane ", last_name: " Doe ", primary_email_address_id: "email_primary",
      email_addresses: [
        { id: "email_other", email_address: "OTHER@example.com", verification: { status: "verified" } },
        { id: "email_primary", email_address: "PRIMARY@example.com", verification: { status: "verified" } }
      ]
    }.to_json))
    described_class.with_request_cache do
      expect(described_class.profile("user_recipient")).to include(email: "primary@example.com", first_name: "Jane", last_name: "Doe")
      expect(described_class.verified_email_addresses("user_recipient")).to eq(["other@example.com", "primary@example.com"])
    end
    expect(http).to have_received(:request).once
    expect(described_class::RequestCache.profiles).to be_nil
  end

  it "retries a short timed-out lookup at a longer timeout but reuses any success" do
    described_class.with_request_cache do
      allow(http).to receive(:request).and_raise(Net::ReadTimeout)
      expect(described_class.profile("user_recipient", timeout: described_class::SIGN_IN_TIMEOUT)).to be_nil
      expect(described_class.profile("user_recipient", timeout: described_class::SIGN_IN_TIMEOUT)).to be_nil
      allow(http).to receive(:request).and_return(response)
      expect(described_class.verified_email_addresses("user_recipient", require_available: true)).to eq(["team@example.com"])
      expect(described_class.profile("user_recipient", timeout: described_class::SIGN_IN_TIMEOUT)).to include(email: "team@example.com")
    end
    expect(Net::HTTP).to have_received(:start).twice
  end

  it "never backfills an unverified primary email" do
    allow(http).to receive(:request).and_return(double(code: "200", body: {
      id: "user_recipient", primary_email_address_id: "email_primary", email_addresses: [
        { id: "email_primary", email_address: "unverified@example.com", verification: { status: "unverified" } }
      ]
    }.to_json))
    expect(described_class.profile("user_recipient")).to include(email: nil, verified_emails: [])
  end

  it "returns unavailable for a malformed profile" do
    allow(http).to receive(:request).and_return(double(code: "200", body: {
      id: "user_recipient", email_addresses: [nil]
    }.to_json))
    expect(described_class.profile("user_recipient")).to be_nil
  end

  it "rejects a well-formed profile belonging to a different authenticated subject" do
    allow(http).to receive(:request).and_return(double(code: "200", body: {
      id: "user_recipient", primary_email_address_id: "email_primary", email_addresses: [
        { id: "email_primary", email_address: "verified@example.test", verification: { status: "verified" } }
      ]
    }.to_json))
    expect(described_class.profile("other_subject")).to be_nil
  end

  describe ".with_deletion_context and .delete_user" do
    it "maps 200 and 204 responses to settled verified_deleted and splits timeouts inside the total budget" do
      %w[200 204].each do |code|
        allow(http).to receive(:request).and_return(double(code: code, body: "{}"))
        captured_outcome = nil
        deleted = described_class.with_deletion_context(timeout: 4.0) do |ctx|
          result = described_class.delete_user("user_delete_ok")
          captured_outcome = ctx[:outcome]
          result
        end
        expect(deleted).to be(true)
        expect(captured_outcome).to eq(status: :settled, outcome_code: "verified_deleted")
      end

      expect(Net::HTTP).to have_received(:start).with(
        "api.clerk.com",
        443,
        hash_including(use_ssl: true, open_timeout: 1.0, read_timeout: 3.0)
      ).twice
      expect(Thread.current[:clerk_deletion_context]).to be_nil
    end

    it "maps 404 responses to settled verified_absent" do
      allow(http).to receive(:request).and_return(double(code: "404", body: "{}"))
      outcome = nil
      deleted = described_class.with_deletion_context(timeout: 3.0) do |ctx|
        result = described_class.delete_user("user_already_gone")
        outcome = ctx[:outcome]
        result
      end
      expect(deleted).to be(true)
      expect(outcome).to eq(status: :settled, outcome_code: "verified_absent")
    end

    it "maps 401/403/422 responses to failed provider_rejected and 500/503 to uncertain provider_uncertain" do
      %w[401 403 422].each do |code|
        allow(http).to receive(:request).and_return(double(code: code, body: "{}"))
        outcome = nil
        deleted = described_class.with_deletion_context(timeout: 3.0) do |ctx|
          result = described_class.delete_user("user_rejected")
          outcome = ctx[:outcome]
          result
        end
        expect(deleted).to be(false)
        expect(outcome).to eq(status: :failed, outcome_code: "provider_rejected")
      end

      %w[500 503].each do |code|
        allow(http).to receive(:request).and_return(double(code: code, body: "{}"))
        outcome = nil
        deleted = described_class.with_deletion_context(timeout: 3.0) do |ctx|
          result = described_class.delete_user("user_server_err")
          outcome = ctx[:outcome]
          result
        end
        expect(deleted).to be(false)
        expect(outcome).to eq(status: :uncertain, outcome_code: "provider_uncertain")
      end
    end

    it "maps timeouts to uncertain transport_timeout and missing credentials to failed not_configured" do
      # A connection timeout raises from Net::HTTP.start before any request is written.
      allow(Net::HTTP).to receive(:start).and_raise(Net::OpenTimeout)
      outcome = nil
      deleted = described_class.with_deletion_context(timeout: 2.0, open_timeout: 0.5, read_timeout: 1.5) do |ctx|
        result = described_class.delete_user("user_open_timeout")
        outcome = ctx[:outcome]
        result
      end
      expect(deleted).to be(false)
      expect(outcome).to eq(status: :uncertain, outcome_code: "transport_timeout")
      expect(http).not_to have_received(:request)

      allow(Net::HTTP).to receive(:start).and_yield(http)
      allow(http).to receive(:request).and_raise(Net::ReadTimeout)
      outcome = nil
      deleted = described_class.with_deletion_context(timeout: 2.0, open_timeout: 0.5, read_timeout: 1.5) do |ctx|
        result = described_class.delete_user("user_read_timeout")
        outcome = ctx[:outcome]
        result
      end
      expect(deleted).to be(false)
      expect(outcome).to eq(status: :uncertain, outcome_code: "transport_timeout")

      allow(ENV).to receive(:[]).with("CLERK_SECRET_KEY").and_return(nil)
      outcome = nil
      deleted = described_class.with_deletion_context(timeout: 2.0) do |ctx|
        result = described_class.delete_user("user_no_creds")
        outcome = ctx[:outcome]
        result
      end
      expect(deleted).to be(false)
      expect(outcome).to eq(status: :failed, outcome_code: "not_configured")
    end

    it "restores thread-local deletion context even when the block raises" do
      expect do
        described_class.with_deletion_context(timeout: 2.0) { raise "boom" }
      end.to raise_error("boom")
      expect(Thread.current[:clerk_deletion_context]).to be_nil
    end
  end
end

require "rails_helper"

RSpec.describe "Health endpoints", type: :request do
  describe "GET /api/v1/health" do
    it "returns a lightweight unauthenticated liveness response" do
      get "/api/v1/health"

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include("status" => "ok")
    end

    it "identifies the running release without querying database or queue readiness" do
      allow(ApplicationRevision).to receive(:current).and_return("B" * 40)
      expect(SystemReadiness).not_to receive(:call)
      get "/api/v1/health"
      expect(response.parsed_body["revision"]).to eq("b" * 40)
    end

    it "does not expose an invalid revision environment value" do
      allow(ApplicationRevision).to receive(:current).and_return("invalid-private-configuration")
      get "/api/v1/health"
      expect(response.parsed_body["revision"]).to be_nil
      expect(response.body).not_to include("invalid-private-configuration")
    end

    it "reports default translation rollout posture with flags off" do
      use_configured_switches
      stub_const("ENV", ENV.to_h.except(
        "HAFAPASS_ENABLED_LOCALES",
        "HAFAPASS_LOCALE_PREVIEW_LOCALES",
        "HAFAPASS_MACHINE_TRANSLATION",
        "HAFAPASS_MACHINE_TRANSLATION_EVENT_IDS",
        "HAFAPASS_TRANSLATION_ALLOWLIST_EVENT_IDS",
        "HAFAPASS_ROLLOUT_ID"
      ))

      get "/api/v1/health"

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include(
        "enabled_locales" => ["en"],
        "preview_locales" => [],
        "machine_translation" => false,
        "machine_translation_allowlist_count" => 0,
        "rollout_id" => nil
      )
      expect(response.parsed_body).not_to have_key("machine_translation_allowlist_event_ids")
      expect(response.parsed_body).not_to have_key("machine_translation_allowlist_scope")
      expect(response.parsed_body).not_to have_key("machine_translation_allowlist_invalid_count")
    end

    it "reports configured rollout posture without ever exposing allowlist event IDs, credentials, or malformed env values" do
      use_configured_switches
      stub_const("ENV", ENV.to_h.merge(
        "HAFAPASS_ENABLED_LOCALES" => "en,ja,invalid-raw-token",
        "HAFAPASS_LOCALE_PREVIEW_LOCALES" => "ko,en,zh-Hant,zh,fil,pt,bad-preview",
        "HAFAPASS_MACHINE_TRANSLATION" => "true",
        "HAFAPASS_MACHINE_TRANSLATION_EVENT_IDS" => "987654,123456,not-an-id",
        "HAFAPASS_ROLLOUT_ID" => "rollout-2027-02-01-step1",
        "GT_API_KEY" => "gt_secret_should_never_leak",
        "GT_PROJECT_ID" => "prj_should_never_leak"
      ))

      get "/api/v1/health"

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include(
        "enabled_locales" => %w[en ja],
        "preview_locales" => %w[ko zh-Hant zh tl pt],
        "machine_translation" => true,
        "machine_translation_allowlist_count" => 3,
        "rollout_id" => "rollout-2027-02-01-step1"
      )
      expect(response.parsed_body).not_to have_key("machine_translation_allowlist_event_ids")
      expect(response.parsed_body).not_to have_key("machine_translation_allowlist_scope")
      expect(response.parsed_body).not_to have_key("machine_translation_allowlist_invalid_count")
      expect(response.body).not_to include(
        "987654",
        "123456",
        "invalid-raw-token",
        "bad-preview",
        "not-an-id",
        "gt_secret_should_never_leak",
        "prj_should_never_leak"
      )
    end

    it "returns nil for a malformed rollout_id instead of echoing raw env content" do
      stub_const("ENV", ENV.to_h.merge("HAFAPASS_ROLLOUT_ID" => "bad rollout id with spaces and secret=123"))
      get "/api/v1/health"
      expect(response.parsed_body["rollout_id"]).to be_nil
      expect(response.body).not_to include("secret=123")
    end
  end

  describe "GET /api/v1/readiness" do
    let(:token) { "readiness-#{SecureRandom.hex(16)}" }

    def readiness(token: nil, configured: self.token)
      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with("READINESS_TOKEN").and_return(configured)
      get "/api/v1/readiness", headers: token ? { "X-Readiness-Token" => token } : {}
    end

    it "gives the public only the verdict and timestamp" do
      readiness

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.keys).to contain_exactly("status", "timestamp")
      expect(response.parsed_body).to include("status" => "ready")
    end

    it "keeps detail private without a matching token, including when no token is configured" do
      readiness(token: "wrong-#{token}")
      expect(response.parsed_body.keys).to contain_exactly("status", "timestamp")
      readiness(token: token, configured: nil)
      expect(response.parsed_body.keys).to contain_exactly("status", "timestamp")
      readiness(token: "", configured: "")
      expect(response.parsed_body.keys).to contain_exactly("status", "timestamp")
    end

    it "returns dependency checks to the token holder without exposing configuration values" do
      readiness(token: token)

      expect(response).to have_http_status(:ok)
      body = response.parsed_body
      expect(body).to include("status" => "ready")
      expect(body.dig("checks", "database")).to include("ready" => true, "status" => "connected",
        "statement_timeout" => a_kind_of(String), "idle_in_transaction_session_timeout" => a_kind_of(String),
        "server_major_version" => a_kind_of(Integer))
      expect(body.dig("checks", "job_queue")).to include("ready" => true, "status" => "test")
      expect(body.dig("checks", "providers")).to include(
        "clerk", "email", "error_monitoring", "object_storage", "stripe_test", "stripe_live"
      )
      expect(body.dig("request_ip_source", "source")).to be_present
      expect(response.body).not_to include("secret", "sk_test_", "pk_test_", token)
    end

    it "reports the database ready even when its settings can't be read" do
      allow_any_instance_of(ActiveRecord::ConnectionAdapters::PostgreSQLAdapter).to receive(:select_value).and_call_original
      allow_any_instance_of(ActiveRecord::ConnectionAdapters::PostgreSQLAdapter)
        .to receive(:select_value).with("SHOW statement_timeout").and_raise(StandardError)
      readiness(token: token)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("checks", "database")).to eq("ready" => true, "status" => "connected")
    end

    it "returns service unavailable to everyone when a required dependency is unavailable" do
      allow(SystemReadiness).to receive(:call).and_return(
        status: "not_ready",
        timestamp: Time.current.iso8601,
        checks: { database: { ready: false, status: "unavailable" } }
      )

      readiness
      expect(response).to have_http_status(:service_unavailable)
      expect(response.parsed_body.keys).to contain_exactly("status", "timestamp")
      expect(response.parsed_body).to include("status" => "not_ready")

      readiness(token: token)
      expect(response).to have_http_status(:service_unavailable)
      expect(response.parsed_body.dig("checks", "database")).to include("status" => "unavailable")
    end
  end
end

require "rails_helper"

RSpec.describe StageSafety do
  let(:settings) { SiteSetting.instance }
  let(:stage_env) do
    {
      "DATABASE_URL" => "postgresql://localhost/hafapass_staging",
      "STAGING_DATABASE_URL" => "postgresql://localhost/hafapass_staging",
      "REDIS_URL" => "redis://localhost:6379/12",
      "STAGING_REDIS_URL" => "redis://localhost:6379/12",
      "CLERK_PUBLISHABLE_KEY" => "pk_test_#{Base64.strict_encode64('fixture.clerk.accounts.dev$')}",
      "CLERK_SECRET_KEY" => "sk_test_fixture",
      "CLERK_ISSUER" => "https://fixture.clerk.accounts.dev",
      "CLERK_JWKS_URL" => nil,
      "FRONTEND_URL" => "https://staging.hafapass.example",
      "PUBLIC_WEB_URL" => "https://staging.hafapass.example",
      "PUBLIC_API_URL" => "https://api-staging.hafapass.example",
      "SECRET_KEY_BASE" => SecureRandom.hex(64),
      "ADMISSION_MANIFEST_PRIVATE_KEY_PEM" => OpenSSL::PKey::RSA.generate(2048).to_pem,
      "ACTIVE_RECORD_ENCRYPTION_PRIMARY_KEY" => SecureRandom.hex(32),
      "ACTIVE_RECORD_ENCRYPTION_DETERMINISTIC_KEY" => SecureRandom.hex(32),
      "ACTIVE_RECORD_ENCRYPTION_KEY_DERIVATION_SALT" => SecureRandom.hex(32),
      "ALLOWED_ORIGINS" => "https://staging.hafapass.example",
      "CLERK_AUTHORIZED_PARTIES" => nil,
      "ENABLE_FIRST_USER_ADMIN_BOOTSTRAP" => "false",
      "HAFAPASS_LAUNCH_SCOPE" => nil,
      "HAFAPASS_LAUNCH_CAPABILITIES" => nil,
      "STRIPE_LIVE_SECRET_KEY" => nil,
      "STRIPE_LIVE_PUBLISHABLE_KEY" => nil,
      "STRIPE_SECRET_KEY" => nil,
      "STRIPE_TEST_SECRET_KEY" => nil,
      "STRIPE_PUBLISHABLE_KEY" => nil,
      "STRIPE_TEST_PUBLISHABLE_KEY" => nil
    }.merge(LaunchCapabilities::POLICY_SWITCHES.to_h { |name| ["HAFAPASS_ALLOWLIST_#{name.upcase}", nil] })
      .merge(LaunchCapabilities::POLICY_SWITCHES.to_h { |name| ["HAFAPASS_POLICY_REVISION_#{name.upcase}", nil] })
  end

  around do |example|
    original = stage_env.keys.index_with { |key| ENV[key] }
    stage_env.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
    example.run
  ensure
    original.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
  end

  it "allows transfers on top of general admission but reports any other added capability" do
    ENV["HAFAPASS_LAUNCH_CAPABILITIES"] = "ticket_transfers"
    expect(described_class.call.dig(:checks, :launch_scope)).to be(true)
    %w[assigned_seating door_card ticket_transfers,advanced_sales_tools not_a_capability].each do |value|
      ENV["HAFAPASS_LAUNCH_CAPABILITIES"] = value
      expect(described_class.call.dig(:checks, :launch_scope)).to be(false), value
    end
  end

  it "boots with all three test allowlists and keeps global policy switches off" do
    allow(Rails).to receive(:env).and_return(ActiveSupport::EnvironmentInquirer.new("staging"))
    switches = %w[age_no_refund_disclosure sponsor_public_claims captain_entered_player_lists]
    expect(described_class::STAGING_LAUNCH_CAPABILITIES).to include(*switches)
    ENV["HAFAPASS_LAUNCH_CAPABILITIES"] = (["ticket_transfers"] + switches).join(",")
    switches.each { |name| ENV["HAFAPASS_ALLOWLIST_#{name.upcase}"] = "101, 202" }

    expect { described_class.validate! }.not_to raise_error
    expect(LaunchCapabilities.public_configuration.values_at(*switches)).to eq([false, false, false])
    expect(LaunchCapabilities.configuration(organization_id: 101).values_at(*switches)).to eq([true, true, true])
    expect(LaunchCapabilities.configuration(organization_id: 303).values_at(*switches)).to eq([false, false, false])
  end

  LaunchCapabilities::POLICY_SWITCHES.each do |name|
    it "rejects an invalid #{name} allowlist and a global activation at staging boot" do
      ENV["HAFAPASS_ALLOWLIST_#{name.upcase}"] = "101,0"
      expect { described_class.validate! }.to raise_error(described_class::ConfigurationError, /launch_scope/)

      ENV["HAFAPASS_ALLOWLIST_#{name.upcase}"] = "101"
      registry = YAML.safe_load_file(PolicyRegistry::DOCUMENT_PATH)
      allow(PolicyRegistry).to receive(:registry).and_return(
        registry.merge("policy_switch_revisions" => { name => "fixture-policy-revision" })
      )
      ENV["HAFAPASS_POLICY_REVISION_#{name.upcase}"] = "fixture-policy-revision"
      expect { described_class.validate! }.to raise_error(described_class::ConfigurationError, /launch_scope/)
    end
  end

  it "rejects missing or short application secrets without disclosing them" do
    [nil, "", " " * 65, "a" * 64, " #{'a' * 65}", "#{'a' * 65} "].each do |value|
      value.nil? ? ENV.delete("SECRET_KEY_BASE") : ENV["SECRET_KEY_BASE"] = value
      expect(described_class.call.dig(:checks, :application_secret)).to be(false)
      expect { described_class.validate! }.to raise_error(
        described_class::ConfigurationError, "Staging configuration failed: application_secret"
      )
    end
    ENV["SECRET_KEY_BASE"] = SecureRandom.hex(33)
    expect(described_class.call.dig(:checks, :application_secret)).to be(true)
  end

  it "requires a persistent RSA private admission key with at least 2048 bits" do
    valid_key = OpenSSL::PKey::RSA.new(ENV.fetch("ADMISSION_MANIFEST_PRIVATE_KEY_PEM"))
    invalid_keys = [nil, "not a private key", valid_key.public_key.to_pem,
      OpenSSL::PKey::RSA.generate(1024).to_pem, OpenSSL::PKey::EC.generate("prime256v1").to_pem]
    invalid_keys.each do |pem|
      pem.nil? ? ENV.delete("ADMISSION_MANIFEST_PRIVATE_KEY_PEM") : ENV["ADMISSION_MANIFEST_PRIVATE_KEY_PEM"] = pem
      expect(described_class.call.dig(:checks, :admission_signing)).to be(false)
      expect { described_class.validate! }.to raise_error(
        described_class::ConfigurationError, "Staging configuration failed: admission_signing"
      )
      expect(described_class.call.to_json).not_to include("BEGIN", "not a private key")
    end
    ENV["ADMISSION_MANIFEST_PRIVATE_KEY_PEM"] = valid_key.to_pem
    expect(described_class.call.dig(:checks, :admission_signing)).to be(true)
  end

  it "requires Active Record encryption keys on staging and verifies runtime usability without disclosing keys" do
    EncryptionConfiguration::REQUIRED_ENV_KEYS.each do |name|
      original = ENV[name]
      [nil, "", "   ", " #{original}", "#{original} ",
        EncryptionConfiguration::LOCAL_FALLBACK_VALUES.first].each do |invalid_value|
        invalid_value.nil? ? ENV.delete(name) : ENV[name] = invalid_value
        expect(described_class.call.dig(:checks, :active_record_encryption)).to be(false), "#{name}=#{invalid_value.inspect}"
        expect { described_class.validate! }.to raise_error(
          described_class::ConfigurationError, "Staging configuration failed: active_record_encryption"
        )
        expect(described_class.call.to_json).not_to include(original)
      end
      ENV[name] = original
    end

    expect(described_class.call(runtime: true).dig(:checks, :active_record_encryption)).to be(true)
    allow(ActiveRecord::Encryption).to receive(:encryptor).and_raise(ActiveRecord::Encryption::Errors::Configuration, "bad key")
    expect(described_class.call(runtime: false).dig(:checks, :active_record_encryption)).to be(true)
    expect(described_class.call(runtime: true).dig(:checks, :active_record_encryption)).to be(false)
    expect(described_class.call(runtime: true).to_json).not_to include("bad key", ENV["ACTIVE_RECORD_ENCRYPTION_PRIMARY_KEY"])
  end



  it "accepts a separate simulation runtime without requiring optional S3 or production provider credentials" do
    expect(described_class.call).to include(ready: true, status: "simulation_only")
    expect { described_class.validate! }.not_to raise_error
    expect(described_class.call.to_json).not_to include("sk_test_", "postgresql://", "clerk.accounts.dev")
  end

  it "rejects missing explicit data isolation, live identity, unsafe origins, bootstrap, live credentials and expanded scope at boot" do
    {
      "STAGING_DATABASE_URL" => nil,
      "STAGING_REDIS_URL" => nil,
      "DATABASE_URL" => "postgresql://localhost/hafapass_production",
      "REDIS_URL" => "redis://localhost:6379/0",
      "CLERK_SECRET_KEY" => "sk_live_fixture",
      "CLERK_PUBLISHABLE_KEY" => "pk_live_fixture",
      "CLERK_ISSUER" => "https://untrusted.example",
      "CLERK_JWKS_URL" => "https://untrusted.example/.well-known/jwks.json",
      "ALLOWED_ORIGINS" => "http://localhost:5173",
      "CLERK_AUTHORIZED_PARTIES" => "https://untrusted.example",
      "FRONTEND_URL" => "http://staging.hafapass.example",
      "PUBLIC_API_URL" => nil,
      "ENABLE_FIRST_USER_ADMIN_BOOTSTRAP" => "true",
      "STRIPE_LIVE_SECRET_KEY" => "sk_live_fixture",
      "STRIPE_TEST_SECRET_KEY" => "sk_live_fixture",
      "HAFAPASS_LAUNCH_SCOPE" => "full",
      "HAFAPASS_LAUNCH_CAPABILITIES" => "assigned_seating"
    }.each do |key, invalid_value|
      original = ENV[key]
      invalid_value.nil? ? ENV.delete(key) : ENV[key] = invalid_value
      expect { described_class.validate! }.to raise_error(described_class::ConfigurationError), key
      original.nil? ? ENV.delete(key) : ENV[key] = original
    end
  end

  context "when staging is running" do
    before do
      allow(Rails).to receive(:env).and_return(ActiveSupport::EnvironmentInquirer.new("staging"))
      allow(SiteSetting).to receive(:instance).and_return(settings)
      allow(ActiveJob::Base).to receive(:queue_adapter_name).and_return("sidekiq")
    end

    it "defaults to general admission and fails readiness after an unsafe persisted payment mode change" do
      allow(settings).to receive(:simulate_mode?).and_return(false)
      allow(SystemReadiness).to receive_messages(
        database_check: { ready: true }, job_queue_check: { ready: true }, worker_check: { ready: true }
      )
      expect(LaunchCapabilities.scope).to eq("general_admission")
      expect(SystemReadiness.call[:status]).to eq("not_ready")
      expect(described_class.call(runtime: true).dig(:checks, :simulated_payments)).to be(false)
    end

    it "fails readiness if persistent application or admission secrets disappear after boot" do
      allow(SystemReadiness).to receive_messages(
        database_check: { ready: true }, job_queue_check: { ready: true }, worker_check: { ready: true }
      )
      %w[SECRET_KEY_BASE ADMISSION_MANIFEST_PRIVATE_KEY_PEM].each do |name|
        original = ENV.delete(name)
        result = SystemReadiness.call
        expect(result[:status]).to eq("not_ready")
        expect(result.dig(:checks, :configuration, :ready)).to be(false)
        ENV[name] = original
      end
    end

    it "requires a durable queue and a registered worker" do
      allow(ActiveJob::Base).to receive(:queue_adapter_name).and_return("async")
      expect(described_class.call(runtime: true).dig(:checks, :durable_jobs)).to be(false)
      allow(ActiveJob::Base).to receive(:queue_adapter_name).and_return("sidekiq")
      require "sidekiq/api"
      allow(Sidekiq::ProcessSet).to receive(:new).and_return(instance_double(Sidekiq::ProcessSet, size: 0))
      expect(SystemReadiness.send(:worker_check)).to include(ready: false)
    end

    it "reports unavailable runtime data as not ready without leaking an exception" do
      allow(SiteSetting).to receive(:instance).and_raise(ActiveRecord::ConnectionNotEstablished, "private database URL")
      result = described_class.call(runtime: true)
      expect(result).to include(ready: false)
      expect(result.dig(:checks, :simulated_payments)).to be(false)
      expect(result.to_json).not_to include("private database URL")
    end

    it "vetoes every production provider even with stale matching approvals" do
      approval = double("copied approval")
      allow(PlatformCapabilities).to receive(:active_approval).and_return(approval)
      (PlatformCapabilities.names - ["policy_register"]).each do |name|
        expect(PlatformCapabilities.configured?(name)).to be(false)
        expect(PlatformCapabilities.enabled?(name)).to be(false)
      end
      expect(EmailService.configured?).to be(false)
      expect(Resend::Emails).not_to receive(:send)
      expect(EmailService.send(:deliver, to: "tester@example.com", subject: "Test", html: "test"))
        .to include(simulated: true)
    end

    it "blocks SDK calls and payout submissions even if persisted settings say live with approval" do
      allow(settings).to receive_messages(simulate_mode?: false, live_mode?: true, can_enable_live?: true)
      expect(Stripe::PaymentIntent).not_to receive(:create)
      expect(Stripe::PaymentIntent).not_to receive(:cancel)
      expect(Stripe::Refund).not_to receive(:create)
      expect { StripeService.create_payment_intent(double("order"), idempotency_key: "stage") }
        .to raise_error(StripeService::PaymentError, /disabled in staging/)
      expect { StripeService.refund_payment("pi_external", idempotency_key: "stage") }
        .to raise_error(StripeService::PaymentError, /disabled in staging/)
      expect { StripeService.cancel_payment_intent("pi_external", idempotency_key: "stage") }
        .to raise_error(StripeService::PaymentError, /cannot cancel/)
      expect(StripeService.payment_enabled?).to be(false)
      expect(StripeService.publishable_key).to be_nil
      expect { PayoutGateway.submit(double("copied payout")) }.to raise_error(PayoutGateway::PayoutError, /disabled in staging/)
    end

    it "still supports simulated refunds and cancellation while rejecting copied real payment identifiers" do
      expect(StripeService.refund_payment("sim_pi_fixture", idempotency_key: "stage").id).to start_with("sim_re_")
      expect(StripeService.cancel_payment_intent("sim_pi_fixture", idempotency_key: "stage").status).to eq("canceled")
      expect { StripeService.refund_payment("pi_external", idempotency_key: "stage") }
        .to raise_error(StripeService::PaymentError, /real payment cannot be refunded/)
    end
  end
end

# frozen_string_literal: true

require "rails_helper"

RSpec.describe LaunchCapabilities do
  let(:switches) { %w[age_no_refund_disclosure sponsor_public_claims captain_entered_player_lists] }

  around do |example|
    keys = %w[HAFAPASS_LAUNCH_SCOPE HAFAPASS_LAUNCH_CAPABILITIES]
    keys += switches.flat_map { |name| ["HAFAPASS_ALLOWLIST_#{name.upcase}", "HAFAPASS_POLICY_REVISION_#{name.upcase}"] }
    original = ENV.to_h.slice(*keys)
    keys.each { |key| ENV.delete(key) }
    ENV["HAFAPASS_LAUNCH_SCOPE"] = "full"
    example.run
  ensure
    keys.each { |key| ENV[key] = original[key] }
  end

  before do
    allow(Rails).to receive(:env).and_return(ActiveSupport::EnvironmentInquirer.new("production"))
  end

  it "keeps all policy switches off under full scope and ignores their names in generic extras" do
    expect(described_class::POLICY_SWITCHES).to eq(switches)
    expect { described_class.validate! }.not_to raise_error
    expect(described_class.public_configuration.values_at(*switches)).to eq([false, false, false])
    expect(described_class.public_configuration.values_at(*described_class::FEATURES)).to all(be(true))

    ENV["HAFAPASS_LAUNCH_CAPABILITIES"] = (switches + ["ticket_transfers"]).join(",")
    %w[full general_admission].each do |scope|
      ENV["HAFAPASS_LAUNCH_SCOPE"] = scope
      expect { described_class.validate! }.not_to raise_error
      expect(described_class.public_configuration.values_at(*switches)).to eq([false, false, false])
      expect(described_class.enabled?(:ticket_transfers)).to be(true)
    end
  end

  %w[age_no_refund_disclosure sponsor_public_claims captain_entered_player_lists].each do |name|
    context "with #{name}" do
      let(:revision_key) { "HAFAPASS_POLICY_REVISION_#{name.upcase}" }
      let(:allowlist_key) { "HAFAPASS_ALLOWLIST_#{name.upcase}" }

      it "activates only this switch globally when explicitly set to the approved revision" do
        ENV[revision_key] = PolicyRegistry.version

        expect { described_class.validate! }.not_to raise_error
        expect(described_class.public_configuration.slice(*switches)).to eq(switches.index_with { |switch| switch == name })
        expect(described_class.enabled?(name, organization_id: 404)).to be(true)
      end

      it "enables only this switch for allowlisted organizations while keeping the global value off" do
        ENV[allowlist_key] = "101, 202"

        expect { described_class.validate! }.not_to raise_error
        expect(described_class.public_configuration.values_at(*switches)).to eq([false, false, false])
        [101, 202].each do |organization_id|
          expect(described_class.configuration(organization_id: organization_id).slice(*switches))
            .to eq(switches.index_with { |switch| switch == name })
        end
        expect(described_class.enabled?(name, organization_id: 303)).to be(false)
      end

      it "refuses an unknown, malformed or unapproved revision even for an allowlisted organization" do
        ENV[allowlist_key] = "101"
        ["unknown", " ", " #{PolicyRegistry.version}", "true"].each do |revision|
          ENV[revision_key] = revision
          expect { described_class.validate! }.to raise_error(described_class::ConfigurationError, /#{revision_key}/)
          expect(described_class).not_to be_configured
          expect(described_class.enabled?(name)).to be(false)
          expect(described_class.enabled?(name, organization_id: 101)).to be(false)
          expect(described_class.enabled?(:ticket_transfers)).to be(true)
        end

        ENV[revision_key] = PolicyRegistry.version
        allow(PolicyRegistry).to receive(:status).and_return("draft")
        expect { described_class.validate! }.to raise_error(described_class::ConfigurationError, /#{revision_key}/)
        expect(described_class.enabled?(name, organization_id: 101)).to be(false)
      end

      it "rejects the whole allowlist at boot if any entry is invalid" do
        %w[0 -3 +3 1.5 1e2 03 101text 9223372036854775808 ,101 101, 101,,102].push(" ").each do |invalid|
          ENV[allowlist_key] = "101,#{invalid}"
          expect { described_class.validate! }.to raise_error(described_class::ConfigurationError, /#{allowlist_key}/)
          expect(described_class).not_to be_configured
          expect(described_class.enabled?(name, organization_id: 101)).to be(false)
        end
      end
    end
  end
end

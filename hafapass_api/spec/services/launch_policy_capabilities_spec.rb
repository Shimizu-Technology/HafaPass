# frozen_string_literal: true

require "rails_helper"

RSpec.describe LaunchCapabilities do
  include ActiveSupport::Testing::TimeHelpers

  let(:switches) { %w[age_no_refund_disclosure sponsor_public_claims captain_entered_player_lists] }
  let(:switch_revisions) { switches.each_with_index.to_h { |name, index| [name, "fixture-revision-#{index + 1}"] } }
  let(:baseline_register) { YAML.safe_load_file(PolicyRegistry::DOCUMENT_PATH) }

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
    expect(described_class::POLICY_SWITCHES).to contain_exactly(*switches, "registration_classification")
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

  it "rejects the approved baseline version for each switch even with an active register approval" do
    approve_register
    expect(PolicyRegistry).to be_production_approved

    switches.each do |name|
      revision_key = "HAFAPASS_POLICY_REVISION_#{name.upcase}"
      ENV[revision_key] = "2026-10-24"
      expect { described_class.validate! }.to raise_error(described_class::ConfigurationError, /#{revision_key}/)
      expect(described_class.enabled?(name)).to be(false)
      ENV.delete(revision_key)
    end
  end

  context "with declared switch revisions" do
    let(:promoted_register) do
      baseline_register.merge("version" => "register-fixture-1", "policy_switch_revisions" => switch_revisions)
    end

    before do
      allow(PolicyRegistry).to receive(:registry).and_return(promoted_register)
      switch_revisions.each { |name, revision| ENV["HAFAPASS_POLICY_REVISION_#{name.upcase}"] = revision }
    end

    it "validates all three distinct revisions without an approval lookup" do
      expect(PolicyRegistry).not_to receive(:production_approved?)
      expect { described_class.validate! }.not_to raise_error
    end

    it "keeps the declared revisions valid across an unrelated register version bump and requires fresh approval" do
      approve_register
      expect(described_class.public_configuration.values_at(*switches)).to eq([true, true, true])

      allow(PolicyRegistry).to receive(:registry).and_return(promoted_register.merge("version" => "register-fixture-2"))
      expect { described_class.validate! }.not_to raise_error
      expect(described_class.public_configuration.values_at(*switches)).to eq([false, false, false])

      approve_register
      ENV.delete("HAFAPASS_POLICY_REVISION_CAPTAIN_ENTERED_PLAYER_LISTS")
      expect(described_class.public_configuration.values_at(*switches)).to eq([true, true, false])
      expect(described_class.enabled?(:sponsor_public_claims, organization_id: 404)).to be(true)
    end

    it "keeps global values off without active approval and preserves a test-organization allowlist" do
      ENV["HAFAPASS_ALLOWLIST_SPONSOR_PUBLIC_CLAIMS"] = "101"

      expect { described_class.validate! }.not_to raise_error
      expect(PolicyRegistry).not_to be_production_approved
      expect(described_class.public_configuration.values_at(*switches)).to eq([false, false, false])
      expect(described_class.enabled?(:sponsor_public_claims, organization_id: 101)).to be(true)
      expect(described_class.enabled?(:sponsor_public_claims, organization_id: 404)).to be(false)
    end

    it "turns global switches off as soon as the active register approval expires" do
      approval = approve_register
      expect(described_class.public_configuration.values_at(*switches)).to eq([true, true, true])

      travel_to(approval.expires_at, with_usec: true) do
        expect(described_class.public_configuration.values_at(*switches)).to eq([false, false, false])
      end
    end

    it "turns global switches off after the active register approval is revoked" do
      approval = approve_register
      expect(described_class.public_configuration.values_at(*switches)).to eq([true, true, true])

      PlatformCapabilityReviews::Manager.revoke!(approval: approval, actor: approval.actor_user, reason: "Fixture approval withdrawn")
      expect(described_class.public_configuration.values_at(*switches)).to eq([false, false, false])
    end
  end

  it "rejects malformed or unknown declarations even when no switch revision is configured" do
    [nil, [], { "door_card" => "fixture" }, { switches.first => 42 }, { switches.first => " invalid revision" }].each do |map|
      allow(PolicyRegistry).to receive(:registry).and_return(baseline_register.merge("policy_switch_revisions" => map))
      expect { described_class.validate! }.to raise_error(described_class::ConfigurationError, /policy_switch_revisions/)
      expect(described_class).not_to be_configured
    end
  end

  def approve_register
    PlatformCapabilityReviews::Manager.quick_approve!(capability: "policy_register", actor: create(:user, :admin))
  end

  %w[age_no_refund_disclosure sponsor_public_claims captain_entered_player_lists].each do |name|
    context "with #{name}" do
      let(:revision_key) { "HAFAPASS_POLICY_REVISION_#{name.upcase}" }
      let(:allowlist_key) { "HAFAPASS_ALLOWLIST_#{name.upcase}" }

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
        allow(PolicyRegistry).to receive(:registry).and_return(
          baseline_register.merge("policy_switch_revisions" => switch_revisions)
        )
        ENV[allowlist_key] = "101"
        other_revision = switch_revisions.except(name).values.first
        ["unknown", " ", " #{switch_revisions.fetch(name)}", "true", other_revision].each do |revision|
          ENV[revision_key] = revision
          expect { described_class.validate! }.to raise_error(described_class::ConfigurationError, /#{revision_key}/)
          expect(described_class).not_to be_configured
          expect(described_class.enabled?(name)).to be(false)
          expect(described_class.enabled?(name, organization_id: 101)).to be(false)
          expect(described_class.enabled?(:ticket_transfers)).to be(true)
        end

        ENV[revision_key] = switch_revisions.fetch(name)
        allow(PolicyRegistry).to receive(:status).and_return("draft")
        expect { described_class.validate! }.to raise_error(described_class::ConfigurationError, /#{revision_key}/)
        expect(described_class.enabled?(name)).to be(false)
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

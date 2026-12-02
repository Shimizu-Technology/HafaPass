# frozen_string_literal: true

require "rails_helper"

RSpec.describe WaiverSigningLink do
  describe ".configured? and .signing_key outside development and test" do
    around do |example|
      original = %w[WAIVER_LINK_SECRET WAIVER_LINK_SECRET_VERSION].index_with { |key| ENV[key] }
      example.run
    ensure
      original.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
    end

    before do
      allow(Rails).to receive(:env).and_return(ActiveSupport::StringInquirer.new("production"))
      ENV.delete("WAIVER_LINK_SECRET_VERSION")
      allow(Rails.application.credentials).to receive(:dig).and_return(nil)
    end

    it "is not configured, and refuses to sign, when the secret is missing or shorter than 32 bytes" do
      ENV.delete("WAIVER_LINK_SECRET")
      expect(described_class.configured?).to be(false)
      expect { described_class.signing_key }.to raise_error(described_class::MissingSecretError, /at least 32 bytes/)

      ENV["WAIVER_LINK_SECRET"] = "short-secret"
      expect(described_class.configured?).to be(false)
      expect { described_class.signing_key }.to raise_error(described_class::MissingSecretError)
    end

    it "is configured with a secret of at least 32 bytes" do
      ENV["WAIVER_LINK_SECRET"] = "x" * 32
      expect(described_class.configured?).to be(true)
      expect(described_class.signing_key.bytesize).to eq(32)
    end
  end
end

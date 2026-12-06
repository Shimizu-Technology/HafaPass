# frozen_string_literal: true

require "rails_helper"

RSpec.describe RegistrationClassification do
  include ActiveSupport::Testing::TimeHelpers

  describe ".drained_at" do
    let(:key) { "HAFAPASS_REGISTRATION_STAMPERS_DRAINED_AT" }
    let(:boot) { Time.iso8601("2026-12-05T10:00:00Z") }

    around do |example|
      previous = ENV[key]
      travel_to(boot) { example.run }
    ensure
      ENV[key] = previous
    end

    before do
      allow(Rails.configuration.x).to receive(:registration_process_booted_at).and_return(boot)
    end

    it "accepts a valid instant before boot and rejects malformed dates and clock parts" do
      ENV[key] = "2026-12-05T18:00:00+10:00"
      expect(described_class.drained_at).to eq(boot - 2.hours)

      [nil, "2026-02-30T08:00:00Z", "2026-12-05T08:00:00", "2026-12-05T07:60:00Z",
        "2026-12-05T08:00:00+05:60", " 2026-12-05T08:00:00Z", "2026-12-04T24:00:00Z"].each do |value|
        ENV[key] = value
        expect(described_class.drained_at).to be_nil
      end
    end

    it "does not enable a future drain timestamp when the wall clock passes it" do
      ENV[key] = (boot + 10.minutes).iso8601
      expect(described_class.drained_at).to be_nil

      travel 1.hour
      expect(described_class.drained_at).to be_nil
    end
  end
end

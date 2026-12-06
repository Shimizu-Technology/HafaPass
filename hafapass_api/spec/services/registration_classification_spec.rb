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

  describe "multi-night passes" do
    let(:classified) { create(:event, doors_open_at: nil) }
    let(:ordinary) { create(:event, organizer_profile: classified.organizer_profile) }

    it "refuses new passes, flag edits and reparenting onto a classified event with edits disabled" do
      allow(described_class).to receive(:enabled?).and_return(true)
      allow(described_class).to receive(:drained_at).and_return(1.hour.ago)
      classified.update!(registration_only: true)
      allow(described_class).to receive(:enabled?).and_return(false)
      type = create(:ticket_type, event: classified)
      pass = create(:ticket_type, event: ordinary, is_pass: true)

      expect { create(:ticket_type, event: classified, is_pass: true) }
        .to raise_error(ActiveRecord::RecordInvalid, /Registration events cannot be part of a multi-night pass/)
      unsaved = build(:event, registration_only: true, doors_open_at: nil)
      expect { create(:ticket_type, event: unsaved, is_pass: true) }
        .to raise_error(ActiveRecord::RecordInvalid, /Registration events cannot be part of a multi-night pass/)
      expect(unsaved).to be_new_record
      expect(type.update(is_pass: true)).to be(false)
      expect(type.reload).not_to be_pass
      expect(pass.update(event: classified)).to be(false)
      expect(pass.reload).to have_attributes(event_id: ordinary.id, is_pass: true)
    end

    it "keeps ordinary passes and distinguishes a legacy registration role from a classified role" do
      series = create(:event_series, organization: classified.organization)
      EventSeriesMembership.insert!({ event_id: classified.id, event_series_id: series.id, role: :registration, position: 0 })
      allow(described_class).to receive(:enabled?).and_return(false)
      legacy_type = create(:ticket_type, event: classified)
      seller = create(:ticket_type, event: ordinary)

      expect(legacy_type.update(is_pass: true)).to be(true)
      expect(legacy_type.update(is_pass: false)).to be(true)
      described_class.assign_external_id!(classified)
      expect(legacy_type.update(is_pass: true)).to be(false)
      expect { seller.ticket_type_included_events.create!(included_event: classified) }
        .to raise_error(ActiveRecord::RecordInvalid, /cannot be part of a multi-night pass/)
      expect { legacy_type.ticket_type_included_events.create!(included_event: ordinary) }
        .to raise_error(ActiveRecord::RecordInvalid, /cannot be part of a multi-night pass/)

      night = create(:event, organizer_profile: ordinary.organizer_profile)
      seller.ticket_type_included_events.create!(included_event: night)
      expect(seller.reload).to be_pass
      expect(seller.update(event: classified, is_pass: false)).to be(false)
      expect(seller.reload).to have_attributes(event_id: ordinary.id, is_pass: true)
      expect(seller.included_events.ids).to eq([night.id])
    end
  end
end

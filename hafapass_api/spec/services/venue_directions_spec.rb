# frozen_string_literal: true

require "rails_helper"

RSpec.describe VenueDirections do
  describe "effective coordinates and overrides" do
    it "falls back to venue coordinates and lets event coordinates override" do
      venue = create(:venue, latitude: 13.514321, longitude: 144.806543)
      event = create(:event, venue: venue, latitude: nil, longitude: nil)

      expect(event.effective_latitude).to eq(BigDecimal("13.514321"))
      expect(event.effective_longitude).to eq(BigDecimal("144.806543"))
      expect(event).to have_coordinates
      expect(described_class.google_maps_url(event)).to eq(
        "https://www.google.com/maps/dir/?api=1&destination=13.514321,144.806543"
      )
      expect(described_class.google_maps_url(event, locale: "ja")).to eq(
        "https://www.google.com/maps/dir/?api=1&destination=13.514321,144.806543&hl=ja"
      )
      expect(described_class.google_maps_url(event, locale: "zh-Hant")).to eq(
        "https://www.google.com/maps/dir/?api=1&destination=13.514321,144.806543&hl=zh-TW"
      )

      event.update!(latitude: 13.4765, longitude: 144.7501)
      expect(event.effective_latitude).to eq(BigDecimal("13.4765"))
      expect(event.effective_longitude).to eq(BigDecimal("144.7501"))
      expect(described_class.google_maps_url(event)).to eq(
        "https://www.google.com/maps/dir/?api=1&destination=13.4765,144.7501"
      )
    end

    it "builds a name and address fallback URL without duplicating the village" do
      event = build(:event, venue: nil, venue_name: "Tumon Pavilion",
        venue_address: "123 Pale San Vitores Rd, Tumon", venue_city: "Tumon",
        latitude: nil, longitude: nil)

      expect(described_class.google_maps_url(event)).to eq(
        "https://www.google.com/maps/dir/?api=1&destination=Tumon%20Pavilion%2C%20123%20Pale%20San%20Vitores%20Rd%2C%20Tumon"
      )
    end
  end

  describe "withheld, TBA, and online events" do
    it "withholds directions, coordinates, and notes for TBA, Secret location, and Online events even with a linked pinned venue" do
      pinned_venue = create(:venue, latitude: 13.514321, longitude: 144.806543)

      %w[Online Virtual Livestream Zoom TBA TBD].push("To be announced", "Secret location").each do |label|
        event = build(:event, venue: pinned_venue, venue_name: label,
          venue_address: "123 Pale San Vitores Rd", venue_city: "Tumon",
          latitude: 13.514321, longitude: 144.806543, getting_there_notes: "Secret gate code 1234")

        expect(described_class.available?(event)).to be(false), "Expected #{label} to withhold directions"
        expect(described_class.coordinates_available?(event)).to be(false)
        expect(described_class.public_location(event)).to be_nil
        expect(described_class.google_maps_url(event)).to be_nil
      end
    end

    it "withholds directions when venue_address itself is TBA or Online" do
      event = build(:event, venue: nil, venue_name: "Special Showcase",
        venue_address: "TBA", venue_city: nil, latitude: 13.5, longitude: 144.8)

      expect(described_class.public_location(event)).to be_nil
      expect(described_class.google_maps_url(event)).to be_nil
    end
  end

  describe "validations and setup copy" do
    it "validates coordinate ranges, pair completeness, and getting_there_notes length" do
      event = build(:event, latitude: 13.5, longitude: nil)
      expect(event).not_to be_valid
      expect(event.errors.full_messages.join).to include("Both latitude and longitude are required")

      event = build(:event, latitude: 95, longitude: 144.8)
      expect(event).not_to be_valid

      event = build(:event, getting_there_notes: "a" * 501)
      expect(event).not_to be_valid
    end

    it "copies coordinates and getting_there_notes during event setup copy" do
      source = create(:event, latitude: 13.514321, longitude: 144.806543,
        getting_there_notes: "Park behind the north lot; enter through Gate B.")

      copied = Events::SetupCopy.new(source).call(
        title: "Cloned Fiesta",
        starts_at: source.starts_at + 7.days,
        ends_at: source.ends_at + 7.days
      )

      expect(copied).to be_persisted
      expect(copied.latitude).to eq(BigDecimal("13.514321"))
      expect(copied.longitude).to eq(BigDecimal("144.806543"))
      expect(copied.getting_there_notes).to eq("Park behind the north lot; enter through Gate B.")
    end
  end
end

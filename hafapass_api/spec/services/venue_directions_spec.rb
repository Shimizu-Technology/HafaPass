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

  describe "hidden and online events" do
    it "skips directions when the event has only an online or TBA placeholder" do
      online = build(:event, venue: nil, venue_name: "Online", venue_address: nil, venue_city: nil,
        latitude: nil, longitude: nil)
      tba = build(:event, venue: nil, venue_name: "TBA", venue_address: "", venue_city: "",
        latitude: nil, longitude: nil)

      expect(described_class.available?(online)).to be(false)
      expect(described_class.google_maps_url(online)).to be_nil
      expect(described_class.available?(tba)).to be(false)
    end

    it "skips directions when an event flags venue_hidden? or online?" do
      event = build(:event, venue_name: "Secret Hall", venue_address: "123 Main", latitude: 13.5, longitude: 144.8)
      event.define_singleton_method(:venue_hidden?) { true }

      expect(described_class.available?(event)).to be(false)
      expect(described_class.coordinates_available?(event)).to be(false)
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

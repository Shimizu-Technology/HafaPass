# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Venue directions API and emails", type: :request do
  let(:admin) { create(:user, :admin) }
  let(:organizer) { create(:user, :organizer) }
  let(:buyer) { create(:user) }
  let(:organization) { create(:organization) }
  let!(:profile) { create(:organizer_profile, :verified, organization: organization, user: organizer) }

  describe "POST /api/v1/map_locations/parse" do
    it "parses coordinates for an organizer or admin and rejects regular buyers" do
      post "/api/v1/map_locations/parse", params: { input: "13.514321, 144.806543" }, headers: auth_headers(buyer)
      expect(response).to have_http_status(:forbidden)

      post "/api/v1/map_locations/parse", params: { input: "https://maps.apple.com/?daddr=13.514321,144.806543&q=Tumon" },
        headers: auth_headers(organizer)
      expect(response).to have_http_status(:ok)
      body = JSON.parse(response.body)
      expect(body).to include(
        "latitude" => 13.514321,
        "longitude" => 144.806543,
        "google_maps_url" => "https://www.google.com/maps/search/?api=1&query=13.514321,144.806543"
      )

      post "/api/v1/map_locations/parse", params: { input: "https://evil.example.com/@13.5,144.8" },
        headers: auth_headers(admin)
      expect(response).to have_http_status(:unprocessable_entity)
    end
  end

  describe "admin venue pre-pinning and event coordinate overrides" do
    it "saves venue coordinates via admin API and exposes them on public events, orders, and tickets" do
      post "/api/v1/admin/venues", params: {
        name: "Tumon Bay Pavilion",
        address: "123 Pale San Vitores Rd",
        village: "Tumon",
        verified: true,
        map_location: "13.514321, 144.806543"
      }, headers: auth_headers(admin)
      expect(response).to have_http_status(:created)
      venue_body = JSON.parse(response.body)
      expect(venue_body).to include("latitude" => 13.514321, "longitude" => 144.806543)

      venue = Venue.find(venue_body["id"])
      event = create(:event, :published, organization: organization, organizer_profile: profile,
        venue: venue, latitude: nil, longitude: nil,
        getting_there_notes: "Enter from Pale San Vitores Rd & park near <Gate B>.")
      ticket_type = create(:ticket_type, event: event)
      order = create(:order, event: event, user: buyer, buyer_email: buyer.email)
      ticket = create(:ticket, event: event, order: order, ticket_type: ticket_type,
        holder_user: buyer, holder_email: buyer.email)

      get "/api/v1/events/#{event.slug}"
      expect(response).to have_http_status(:ok)
      expect(JSON.parse(response.body)).to include(
        "latitude" => 13.514321,
        "longitude" => 144.806543,
        "getting_there_notes" => "Enter from Pale San Vitores Rd & park near <Gate B>."
      )

      get "/api/v1/orders/#{order.id}", headers: auth_headers(buyer)
      expect(response).to have_http_status(:ok)
      expect(JSON.parse(response.body).fetch("event")).to include(
        "latitude" => 13.514321,
        "longitude" => 144.806543,
        "getting_there_notes" => "Enter from Pale San Vitores Rd & park near <Gate B>."
      )

      get "/api/v1/me/tickets", headers: auth_headers(buyer)
      expect(response).to have_http_status(:ok)
      expect(JSON.parse(response.body).dig("tickets", 0, "event")).to include(
        "venue_address" => venue.address,
        "latitude" => 13.514321,
        "longitude" => 144.806543,
        "getting_there_notes" => "Enter from Pale San Vitores Rd & park near <Gate B>."
      )

      get "/api/v1/tickets/#{ticket.display_credential}", headers: auth_headers(buyer)
      expect(response).to have_http_status(:ok)
      expect(JSON.parse(response.body).fetch("event")).to include(
        "latitude" => 13.514321,
        "longitude" => 144.806543,
        "getting_there_notes" => "Enter from Pale San Vitores Rd & park near <Gate B>."
      )
    end
  end

  describe "organizer event updates and venue-change notices" do
    it "records a venue_changed notice when coordinates or getting_there_notes change on a published event" do
      event = create(:event, :published, organization: organization, organizer_profile: profile,
        venue_name: "Tumon Pavilion", venue_address: "123 Pale San Vitores Rd", venue_city: "Tumon",
        latitude: 13.514321, longitude: 144.806543, getting_there_notes: "Use North Gate")

      put "/api/v1/organizer/events/#{event.id}", params: {
        latitude: 13.520000,
        longitude: 144.810000,
        getting_there_notes: "Use South Gate instead",
        change_reason: "Entrance moved for parking"
      }, headers: auth_headers(organizer)

      expect(response).to have_http_status(:ok)
      change = event.event_changes.last
      expect(change.change_type).to eq("venue_changed")
      expect(change.before_data).to include("latitude" => 13.514321, "getting_there_notes" => "Use North Gate")
      expect(change.after_data).to include("latitude" => 13.52, "getting_there_notes" => "Use South Gate instead")
    end
  end

  describe "buyer emails" do
    it "includes Get directions link and escaped getting_there_notes in order confirmation and event reminder emails" do
      event = create(:event, :published, organization: organization, organizer_profile: profile,
        venue_name: "Tumon Pavilion", venue_address: "123 Pale San Vitores Rd", venue_city: "Tumon",
        latitude: 13.514321, longitude: 144.806543,
        getting_there_notes: "Enter at <Gate B> & park free.")
      ticket_type = create(:ticket_type, event: event)
      order = create(:order, event: event, user: buyer, buyer_email: buyer.email)
      create(:ticket, event: event, order: order, ticket_type: ticket_type)

      confirmation_delivery = MessageDelivery.create!(
        order: order, event: event, channel: "email", template: "order_confirmation",
        recipient: buyer.email, provider: "simulated", payload_digest: "d1", status: :queued
      )
      confirmation = EmailService.prepare_delivery_payload(confirmation_delivery)
      expect(confirmation.fetch("html")).to include("https://www.google.com/maps/dir/?api=1&amp;destination=13.514321,144.806543")
      expect(confirmation.fetch("html")).to include("Get directions")
      expect(confirmation.fetch("html")).to include("Enter at &lt;Gate B&gt; &amp; park free.")
      expect(confirmation.fetch("html")).not_to include("<Gate B>")

      reminder = EventReminder.create!(user: buyer, event: event, remind_at: 1.hour.ago, status: :pending)
      reminder_delivery = MessageDelivery.create!(
        event: event, channel: "email", template: "event_reminder",
        recipient: buyer.email, provider: "simulated", payload_digest: "d2", status: :queued,
        metadata: { "event_reminder_id" => reminder.id }
      )
      reminder_payload = EmailService.prepare_delivery_payload(reminder_delivery)
      expect(reminder_payload.fetch("html")).to include("https://www.google.com/maps/dir/?api=1&amp;destination=13.514321,144.806543")
      expect(reminder_payload.fetch("html")).to include("Get directions")
      expect(reminder_payload.fetch("html")).to include("Enter at &lt;Gate B&gt; &amp; park free.")
    end
  end
end

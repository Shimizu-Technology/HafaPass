# frozen_string_literal: true

require "rails_helper"
require "pdf/reader"

RSpec.describe "Venue directions API and emails", type: :request do
  include ActiveJob::TestHelper
  include ActiveSupport::Testing::TimeHelpers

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

    it "returns 422 instead of 500 when an upstream maps server returns a malformed HTTP response" do
      allow(Resolv::DNS).to receive(:open).and_yield(double("DNS", "timeouts=" => nil, getaddresses: ["142.250.190.78"]))
      bad_http = instance_double(Net::HTTP)
      allow(Net::HTTP).to receive(:new).and_return(bad_http)
      allow(bad_http).to receive(:ipaddr=)
      allow(bad_http).to receive(:use_ssl=)
      allow(bad_http).to receive(:open_timeout=)
      allow(bad_http).to receive(:read_timeout=)
      allow(bad_http).to receive(:write_timeout=)
      allow(bad_http).to receive(:ssl_timeout=)
      allow(bad_http).to receive(:max_retries=)
      allow(bad_http).to receive(:start).and_raise(Net::HTTPBadResponse.new("bad response"))

      post "/api/v1/map_locations/parse", params: { input: "https://maps.app.goo.gl/badresp" },
        headers: auth_headers(organizer)

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to include("Could not reach the maps service")
    end

    it "throttles POST /api/v1/map_locations/parse per user and per IP" do
      freeze_time do
        app = Rack::Attack.new(->(_env) { [200, {}, []] })
        allow(ClerkAuthenticator).to receive(:verify).with("tok-user-1").and_return({ "sub" => "clerk_user_1" })
        allow(ClerkAuthenticator).to receive(:verify).with("tok-user-2").and_return({ "sub" => "clerk_user_2" })
        allow(ClerkAuthenticator).to receive(:verify).with("tok-user-3").and_return({ "sub" => "clerk_user_3" })

        # Per-user 1-minute limit (10/min) across path variants
        paths = ["/api/v1/map_locations/parse", "/api/v1/map_locations/parse.json", "//api/v1/map_locations/parse/"]
        10.times do |i|
          env = Rack::MockRequest.env_for(paths[i % 3], method: "POST",
            "REMOTE_ADDR" => "203.0.113.10", "HTTP_AUTHORIZATION" => "Bearer tok-user-1")
          env["PATH_INFO"] = paths[i % 3]
          expect(app.call(env).first).to eq(200)
        end
        env_over_user = Rack::MockRequest.env_for("/api/v1/map_locations/parse", method: "POST",
          "REMOTE_ADDR" => "203.0.113.11", "HTTP_AUTHORIZATION" => "Bearer tok-user-1")
        expect(app.call(env_over_user).first).to eq(429)

        # Per-IP 1-minute limit (20/min) across distinct users on the same IP
        10.times do
          env = Rack::MockRequest.env_for("/api/v1/map_locations/parse", method: "POST",
            "REMOTE_ADDR" => "203.0.113.10", "HTTP_AUTHORIZATION" => "Bearer tok-user-2")
          expect(app.call(env).first).to eq(200)
        end
        env_over_ip = Rack::MockRequest.env_for("/api/v1/map_locations/parse", method: "POST",
          "REMOTE_ADDR" => "203.0.113.10", "HTTP_AUTHORIZATION" => "Bearer tok-user-3")
        expect(app.call(env_over_ip).first).to eq(429)
      end
    end
  end

  describe "admin venue pre-pinning, wallet refresh, and event coordinate overrides" do
    it "saves venue coordinates via admin API and exposes them on public events, orders, and tickets without nested raw venue coords" do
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
      event_body = JSON.parse(response.body)
      expect(event_body).to include(
        "latitude" => 13.514321,
        "longitude" => 144.806543,
        "getting_there_notes" => "Enter from Pale San Vitores Rd & park near <Gate B>."
      )
      expect(event_body.fetch("venue")).not_to have_key("latitude")
      expect(event_body.fetch("venue")).not_to have_key("longitude")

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

    it "refreshes wallet passes for inheriting events when an admin updates a venue pin" do
      venue = create(:venue, latitude: 13.514321, longitude: 144.806543)
      inheriting_event = create(:event, :published, organization: organization, organizer_profile: profile,
        venue: venue, latitude: nil, longitude: nil)
      overridden_event = create(:event, :published, organization: organization, organizer_profile: profile,
        venue: venue, latitude: 13.4765, longitude: 144.7501)

      inheriting_ticket = create(:ticket, event: inheriting_event, ticket_type: create(:ticket_type, event: inheriting_event))
      overridden_ticket = create(:ticket, event: overridden_event, ticket_type: create(:ticket_type, event: overridden_event))
      WalletPass.record!(provider: "apple", serial_number: "serial-inherit-#{inheriting_ticket.id}", ticket: inheriting_ticket)
      WalletPass.record!(provider: "apple", serial_number: "serial-override-#{overridden_ticket.id}", ticket: overridden_ticket)

      clear_enqueued_jobs
      patch "/api/v1/admin/venues/#{venue.id}", params: {
        latitude: 13.520000,
        longitude: 144.810000
      }, headers: auth_headers(admin)

      expect(response).to have_http_status(:ok)
      enqueued_event_ids = enqueued_jobs
        .select { |job| job["job_class"] == "WalletPassFanoutJob" }
        .map { |job| job["arguments"].first }
      expect(enqueued_event_ids).to eq([inheriting_event.id])
    end
  end

  describe "location privacy for TBA events with a linked, pinned venue" do
    it "withholds coordinates and notes across public APIs, emails, PDF, and wallets" do
      pinned_venue = create(:venue, name: "Tumon Bay Pavilion", address: "123 Pale San Vitores Rd",
        village: "Tumon", latitude: 13.514321, longitude: 144.806543)
      event = create(:event, :published, organization: organization, organizer_profile: profile,
        venue: pinned_venue, latitude: 13.514321, longitude: 144.806543,
        getting_there_notes: "Secret entrance off Lagoon Loop.")
      event.update!(venue_name: "TBA")

      ticket_type = create(:ticket_type, event: event)
      order = create(:order, event: event, user: buyer, buyer_email: buyer.email)
      ticket = create(:ticket, event: event, order: order, ticket_type: ticket_type,
        holder_user: buyer, holder_email: buyer.email)

      # 1. Public event API
      get "/api/v1/events/#{event.slug}"
      expect(response).to have_http_status(:ok)
      event_body = JSON.parse(response.body)
      expect(event_body["latitude"]).to be_nil
      expect(event_body["longitude"]).to be_nil
      expect(event_body["getting_there_notes"]).to be_nil
      expect(event_body.fetch("venue")).not_to have_key("latitude")
      expect(event_body.fetch("venue")).not_to have_key("longitude")
      expect(response.body).not_to include("13.514321", "144.806543", "Secret entrance")

      # 2. Order, My Tickets, and single Ticket APIs
      get "/api/v1/orders/#{order.id}", headers: auth_headers(buyer)
      expect(response.body).not_to include("13.514321", "144.806543", "Secret entrance")

      get "/api/v1/me/tickets", headers: auth_headers(buyer)
      expect(response.body).not_to include("13.514321", "144.806543", "Secret entrance")

      get "/api/v1/tickets/#{ticket.display_credential}", headers: auth_headers(buyer)
      expect(response.body).not_to include("13.514321", "144.806543", "Secret entrance")

      # 3. Emails (confirmation and reminder)
      confirmation_delivery = MessageDelivery.create!(
        order: order, event: event, channel: "email", template: "order_confirmation",
        recipient: buyer.email, provider: "simulated", payload_digest: "tba-c1", status: :queued
      )
      confirmation_html = EmailService.prepare_delivery_payload(confirmation_delivery).fetch("html")
      expect(confirmation_html).not_to include("13.514321", "144.806543", "Get directions", "Secret entrance")

      reminder = EventReminder.create!(user: buyer, event: event, remind_at: 1.hour.ago, status: :pending)
      reminder_delivery = MessageDelivery.create!(
        event: event, channel: "email", template: "event_reminder",
        recipient: buyer.email, provider: "simulated", payload_digest: "tba-r1", status: :queued,
        metadata: { "event_reminder_id" => reminder.id }
      )
      reminder_html = EmailService.prepare_delivery_payload(reminder_delivery).fetch("html")
      expect(reminder_html).not_to include("13.514321", "144.806543", "Get directions", "Secret entrance")

      # 4. PDF ticket
      pdf_bytes = TicketPdfGenerator.new(ticket).generate
      reader = PDF::Reader.new(StringIO.new(pdf_bytes))
      pdf_text = reader.pages.map(&:text).join("\n")
      expect(pdf_text).not_to include("Get directions", "Secret entrance", "13.514321", "144.806543")

      # 5. Google Wallet class
      stub_const("ENV", ENV.to_h.merge("GOOGLE_WALLET_ISSUER_ID" => "3388000000022222222"))
      google_class = Wallet::GoogleTicketObject.event_class(event)
      expect(google_class).not_to have_key(:locations)
      expect(google_class.to_json).not_to include("13.514321", "144.806543")
    end
  end

  describe "organizer event updates, stale pins, and venue-change notices" do
    it "clears a stale event-level pin when switching to a different saved venue unless new coordinates are set" do
      venue_a = create(:venue, name: "Venue A", address: "100 First Ave", village: "Tamuning",
        latitude: 13.490000, longitude: 144.780000)
      venue_b = create(:venue, name: "Venue B", address: "200 Second Ave", village: "Hagatna",
        latitude: 13.475000, longitude: 144.749000)
      event = create(:event, :published, organization: organization, organizer_profile: profile,
        venue: venue_a, latitude: 13.491111, longitude: 144.781111)

      put "/api/v1/organizer/events/#{event.id}", params: {
        venue_id: venue_b.id,
        change_reason: "Moved to Venue B"
      }, headers: auth_headers(organizer)

      expect(response).to have_http_status(:ok)
      event.reload
      expect(event.venue_id).to eq(venue_b.id)
      expect(event.latitude).to be_nil
      expect(event.longitude).to be_nil
      expect(event.effective_latitude).to eq(BigDecimal("13.475"))
      expect(event.effective_longitude).to eq(BigDecimal("144.749"))
      expect(event.event_changes.last.after_data).to include("latitude" => 13.475, "longitude" => 144.749)

      # Explicitly supplying new coordinates on venue switch keeps them
      put "/api/v1/organizer/events/#{event.id}", params: {
        venue_id: venue_a.id,
        latitude: 13.492222,
        longitude: 144.782222,
        change_reason: "Moved back with custom gate pin"
      }, headers: auth_headers(organizer)

      expect(response).to have_http_status(:ok)
      event.reload
      expect(event.latitude).to eq(BigDecimal("13.492222"))
      expect(event.longitude).to eq(BigDecimal("144.782222"))
    end

    it "does not require a change reason or send a venue_changed notice when adding a first pin or first getting-there notes" do
      event = create(:event, :published, organization: organization, organizer_profile: profile,
        venue: nil, venue_name: "Tumon Pavilion", venue_address: "123 Pale San Vitores Rd", venue_city: "Tumon",
        latitude: nil, longitude: nil, getting_there_notes: nil)

      expect {
        put "/api/v1/organizer/events/#{event.id}", params: {
          latitude: 13.514321,
          longitude: 144.806543,
          getting_there_notes: "Park in the north lot."
        }, headers: auth_headers(organizer)
      }.not_to change(EventChange, :count)

      expect(response).to have_http_status(:ok)
      expect(event.reload.latitude).to eq(BigDecimal("13.514321"))
      expect(event.getting_there_notes).to eq("Park in the north lot.")
    end

    it "records a venue_changed notice when existing coordinates or getting_there_notes change on a published event" do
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

    it "does not call MapLocationParser when a non-manage_events member sends map_location on PATCH" do
      marketer = create(:user)
      create(:organization_membership, organization: organization, user: marketer, role: :marketer)
      event = create(:event, :published, organization: organization, organizer_profile: profile,
        title: "Original Title", latitude: nil, longitude: nil)

      expect(MapLocationParser).not_to receive(:call)

      patch "/api/v1/organizer/events/#{event.id}", params: {
        title: "Updated Title",
        map_location: "https://maps.app.goo.gl/should-not-resolve"
      }, headers: auth_headers(marketer).merge("X-Organization-Id" => organization.id.to_s)

      expect(response).to have_http_status(:ok)
      expect(event.reload.title).to eq("Updated Title")
      expect(event.latitude).to be_nil
      expect(event.longitude).to be_nil
    end

    it "resolves map_location before acquiring event or ticket-type locks on PATCH" do
      event = create(:event, :published, organization: organization, organizer_profile: profile,
        latitude: nil, longitude: nil)
      create(:ticket_type, event: event)

      baseline_open_transactions = ActiveRecord::Base.connection.open_transactions
      lock_sql_before_parse = nil
      open_transactions_during_parse = nil
      seen_lock_sql = []

      subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |_name, _start, _finish, _id, payload|
        sql = payload[:sql].to_s
        seen_lock_sql << sql if sql.match?(/\bFOR\s+(?:NO\s+KEY\s+UPDATE|KEY\s+SHARE|UPDATE)\b/i)
      end

      allow(MapLocationParser).to receive(:call).with("https://maps.app.goo.gl/tumonpin").and_wrap_original do |_orig, _input|
        lock_sql_before_parse = seen_lock_sql.dup
        open_transactions_during_parse = ActiveRecord::Base.connection.open_transactions
        MapLocationParser::Result.new(latitude: BigDecimal("13.514321"), longitude: BigDecimal("144.806543"), error: nil)
      end

      begin
        patch "/api/v1/organizer/events/#{event.id}", params: {
          map_location: "https://maps.app.goo.gl/tumonpin"
        }, headers: auth_headers(organizer)
      ensure
        ActiveSupport::Notifications.unsubscribe(subscriber)
      end

      expect(response).to have_http_status(:ok)
      expect(lock_sql_before_parse).to eq([])
      expect(open_transactions_during_parse).to eq(baseline_open_transactions)
      expect(seen_lock_sql.any? { |sql| sql.match?(/\bFOR\s+NO\s+KEY\s+UPDATE\b/i) }).to be(true)
      expect(event.reload.latitude).to eq(BigDecimal("13.514321"))
      expect(event.longitude).to eq(BigDecimal("144.806543"))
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
      expect(confirmation.fetch("html")).to include("https://www.google.com/maps/dir/?api=1&amp;destination=13.514321,144.806543&amp;hl=en")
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
      expect(reminder_payload.fetch("html")).to include("https://www.google.com/maps/dir/?api=1&amp;destination=13.514321,144.806543&amp;hl=en")
      expect(reminder_payload.fetch("html")).to include("Get directions")
      expect(reminder_payload.fetch("html")).to include("Enter at &lt;Gate B&gt; &amp; park free.")
    end
  end
end

require "rails_helper"

RSpec.describe "Api::V1::Waitlist", type: :request do
  let(:organizer_profile) { create(:organizer_profile) }
  let(:event) { create(:event, :published, organizer_profile: organizer_profile, starts_at: 5.days.from_now) }
  let!(:ga_ticket) { create(:ticket_type, event: event, name: "General Admission", price_cents: 2500, quantity_available: 100) }

  describe "POST /api/v1/events/:slug/waitlist" do
    let(:valid_params) do
      { email: "fan@example.com", name: "Test Fan", quantity: 2, ticket_type_id: ga_ticket.id }
    end

    it "creates a waitlist entry and returns position" do
      post "/api/v1/events/#{event.slug}/waitlist", params: valid_params
      expect(response).to have_http_status(:created)

      json = JSON.parse(response.body)
      expect(json["email"]).to eq("fan@example.com")
      expect(json["position"]).to eq(1)
      expect(json["quantity"]).to eq(2)
      expect(json["status"]).to eq("waiting")
      expect(json["management_token"]).to be_present
    end

    it "auto-increments position" do
      create(:waitlist_entry, event: event, ticket_type: ga_ticket, email: "first@example.com")

      post "/api/v1/events/#{event.slug}/waitlist", params: valid_params
      json = JSON.parse(response.body)
      expect(json["position"]).to eq(2)
    end

    it "prevents duplicate entries for same email + ticket type" do
      create(:waitlist_entry, event: event, ticket_type: ga_ticket, email: "fan@example.com")

      post "/api/v1/events/#{event.slug}/waitlist", params: valid_params
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body).to include(
        "code" => "waitlist_already_joined",
        "errors" => ["Email is already on the waitlist for this ticket type"]
      )
    end

    it "maps concurrent duplicate database uniqueness collisions to waitlist_already_joined" do
      allow_any_instance_of(WaitlistEntry).to receive(:save).and_raise(ActiveRecord::RecordNotUnique.new("duplicate"))

      post "/api/v1/events/#{event.slug}/waitlist", params: valid_params
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body).to eq(
        "code" => "waitlist_already_joined",
        "errors" => ["Email is already on the waitlist for this ticket type"]
      )
    end

    it "reports validation errors when rejoining a cancelled entry" do
      existing = create(:waitlist_entry, event: event, ticket_type: ga_ticket, email: "fan@example.com", status: :cancelled)
      post "/api/v1/events/#{event.slug}/waitlist", params: valid_params.merge(quantity: 11)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("errors")).to be_present
      expect(response.parsed_body["code"]).to eq("waitlist_invalid_quantity")
      expect(existing.reload).to be_cancelled
    end

    it "rejects invalid email" do
      post "/api/v1/events/#{event.slug}/waitlist", params: { email: "bad", name: "Test" }
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("waitlist_invalid_email")
      expect(response.parsed_body.fetch("errors")).to be_present
    end

    it "rejects quantity > 10" do
      post "/api/v1/events/#{event.slug}/waitlist", params: valid_params.merge(quantity: 11)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("waitlist_invalid_quantity")
      expect(response.parsed_body.fetch("errors")).to be_present
    end

    it "returns waitlist_validation_failed when multiple waitlist fields are invalid" do
      post "/api/v1/events/#{event.slug}/waitlist", params: { email: "bad", name: "Test", quantity: 11 }
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("waitlist_validation_failed")
      expect(response.parsed_body.fetch("errors").length).to be >= 2
    end

    it "returns waitlist_ticket_type_not_found for nonexistent or unlisted ticket types without disclosing existence" do
      hidden_ticket = create(:ticket_type, event: event, name: "VIP Hidden", price_cents: 5000, quantity_available: 10, visibility: "hidden")

      [hidden_ticket.id, 999_999].each do |ticket_type_id|
        post "/api/v1/events/#{event.slug}/waitlist", params: valid_params.merge(ticket_type_id: ticket_type_id)
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body).to eq(
          "errors" => ["Ticket type not found for this event"],
          "code" => "waitlist_ticket_type_not_found"
        )
      end
    end

    it "returns event_not_found for nonexistent or unpublished events without disclosing existence" do
      draft_event = create(:event, status: :draft, organizer_profile: organizer_profile, starts_at: 5.days.from_now)

      [draft_event.slug, "nonexistent-event-slug"].each do |slug|
        post "/api/v1/events/#{slug}/waitlist", params: valid_params
        expect(response).to have_http_status(:not_found)
        expect(response.parsed_body).to eq(
          "error" => "Event not found",
          "code" => "event_not_found"
        )
      end
    end

    it "allows entry without ticket_type_id (any ticket)" do
      post "/api/v1/events/#{event.slug}/waitlist", params: { email: "any@example.com", name: "Any Fan" }
      expect(response).to have_http_status(:created)
      json = JSON.parse(response.body)
      expect(json["ticket_type_id"]).to be_nil
    end
  end

  describe "GET /api/v1/events/:slug/waitlist/status" do
    it "returns entries for given email" do
      entry = create(:waitlist_entry, event: event, ticket_type: ga_ticket, email: "fan@example.com")

      get "/api/v1/events/#{event.slug}/waitlist/status",
        params: { management_token: entry.management_credential }
      expect(response).to have_http_status(:ok)
      json = JSON.parse(response.body)
      expect(json["entries"].length).to eq(1)
      expect(json["entries"][0]["position"]).to eq(entry.position)
    end

    %w[queued sent delivered delayed failed].each do |delivery_status|
      it "reports whether the current availability email was accepted (#{delivery_status})" do
        entry = create(:waitlist_entry, event: event, status: :notified, notified_at: Time.current)
        create(:message_delivery, event: event, template: "waitlist_notification", recipient: entry.email,
          status: delivery_status, idempotency_key: "waitlist-notification/#{entry.id}/#{entry.notified_at.iso8601(6)}")

        get "/api/v1/events/#{event.slug}/waitlist/status", params: { management_token: entry.management_credential }
        expect(response).to have_http_status(:ok)
        expect(JSON.parse(response.body).fetch("entries").first.fetch("availability_email_sent"))
          .to eq(%w[sent delivered delayed].include?(delivery_status))
      end
    end

    it "does not use an older notification round to imply the current email was sent" do
      entry = create(:waitlist_entry, event: event, status: :notified, notified_at: Time.current)
      create(:message_delivery, event: event, template: "waitlist_notification", recipient: entry.email,
        status: :sent, idempotency_key: "waitlist-notification/#{entry.id}/#{1.hour.ago.iso8601(6)}")

      get "/api/v1/events/#{event.slug}/waitlist/status", params: { management_token: entry.management_credential }
      expect(JSON.parse(response.body).fetch("entries").first.fetch("availability_email_sent")).to be(false)
    end

    it "does not allow email-only enumeration" do
      get "/api/v1/events/#{event.slug}/waitlist/status", params: { email: "fan@example.com" }
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body).to eq(
        "error" => "Waitlist entry not found",
        "code" => "waitlist_entry_not_found"
      )
    end

    it "requires a signed management credential" do
      get "/api/v1/events/#{event.slug}/waitlist/status"
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body).to eq(
        "error" => "Waitlist entry not found",
        "code" => "waitlist_entry_not_found"
      )
    end

    it "distinguishes missing or unpublished events (event_not_found) from invalid credentials on a published event without disclosing existence" do
      draft_event = create(:event, status: :draft, organizer_profile: organizer_profile, starts_at: 5.days.from_now)
      draft_entry = create(:waitlist_entry, event: draft_event, email: "draft-fan@example.com")

      [
        [draft_event.slug, draft_entry.management_credential],
        ["nonexistent-event-slug", "invalid-token"]
      ].each do |slug, token|
        get "/api/v1/events/#{slug}/waitlist/status", params: { management_token: token }
        expect(response).to have_http_status(:not_found)
        expect(response.parsed_body).to eq(
          "error" => "Event not found",
          "code" => "event_not_found"
        )
      end

      get "/api/v1/events/#{event.slug}/waitlist/status", params: { management_token: draft_entry.management_credential }
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body).to eq(
        "error" => "Waitlist entry not found",
        "code" => "waitlist_entry_not_found"
      )
    end
  end

  describe "DELETE /api/v1/events/:slug/waitlist" do
    it "cancels active waitlist entries" do
      entry = create(:waitlist_entry, event: event, ticket_type: ga_ticket, email: "fan@example.com")

      delete "/api/v1/events/#{event.slug}/waitlist", params: { management_token: entry.management_credential }
      expect(response).to have_http_status(:no_content)
      expect(WaitlistEntry.last.status).to eq("cancelled")
    end

    it "returns 404 when no entries found" do
      delete "/api/v1/events/#{event.slug}/waitlist", params: { management_token: "invalid" }
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body).to eq(
        "error" => "Waitlist entry not found",
        "code" => "waitlist_entry_not_found"
      )
    end

    it "returns waitlist_entry_inactive when leaving an inactive entry with a valid credential" do
      entry = create(:waitlist_entry, event: event, ticket_type: ga_ticket, email: "fan@example.com", status: :expired)

      delete "/api/v1/events/#{event.slug}/waitlist", params: { management_token: entry.management_credential }
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body).to eq(
        "error" => "No active waitlist entry found",
        "code" => "waitlist_entry_inactive"
      )
    end
  end
end

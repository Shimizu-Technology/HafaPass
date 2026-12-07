# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Box office admission context", type: :request do
  let(:profile) { create(:organizer_profile) }
  let(:organization) { profile.organization }
  let(:event) { create(:event, :published, organizer_profile: profile, age_restriction: :eighteen_plus, starts_at: 1.hour.ago, ends_at: 5.hours.from_now) }
  let(:ticket_type) { create(:ticket_type, event: event, door_check_mode: "instant", door_alert_label: "VIP only") }
  let(:user) { create(:user) }
  let(:headers) { auth_headers(user).merge("X-Organization-Id" => organization.id.to_s) }

  before do
    create(:organization_membership, organization: organization, user: user, role: :manager)
    create(:event_staff_assignment, event: event, user: user, role: :box_office)
    ticket_type
  end

  describe "GET admission_context" do
    it "returns derived verify and prefixed age alert for a restricted type stored as instant" do
      get "/api/v1/organizer/events/#{event.id}/box_office/admission_context", headers: headers
      expect(response).to have_http_status(:ok)
      rows = response.parsed_body["rows"]
      expect(rows).to be_an(Array)

      row = rows.find { |r| r["ticket_type_id"] == ticket_type.id }
      expect(row).to be_present
      expect(row["door_check_mode"]).to eq("verify")
      expect(row["door_alert_label"]).to eq("CHECK ID · 18+ — VIP only")
      expect(row["restricted"]).to be true
      expect(row["stored_door_check_mode"]).to eq("instant")
      expect(row["min_age"]).to eq(18)
    end

    it "returns stored mode for an unrestricted type" do
      unrestricted_event = create(:event, :published, organizer_profile: profile, age_restriction: :all_ages)
      unrestricted_type = create(:ticket_type, event: unrestricted_event, door_check_mode: "instant")
      create(:event_staff_assignment, event: unrestricted_event, user: user, role: :box_office)

      get "/api/v1/organizer/events/#{unrestricted_event.id}/box_office/admission_context", headers: headers
      expect(response).to have_http_status(:ok)
      rows = response.parsed_body["rows"]
      row = rows.find { |r| r["ticket_type_id"] == unrestricted_type.id }
      expect(row["door_check_mode"]).to eq("instant")
      expect(row["restricted"]).to be false
      expect(row["door_alert_label"]).to be_nil
    end

    it "includes age_21_plus alert" do
      event.update!(age_restriction: :twenty_one_plus)
      get "/api/v1/organizer/events/#{event.id}/box_office/admission_context", headers: headers
      row = response.parsed_body["rows"].find { |r| r["ticket_type_id"] == ticket_type.id }
      expect(row["door_alert_label"]).to eq("CHECK ID · 21+ — VIP only")
      expect(row["min_age"]).to eq(21)
    end

    it "returns no-store cache control" do
      get "/api/v1/organizer/events/#{event.id}/box_office/admission_context", headers: headers
      expect(response.headers["Cache-Control"]).to include("no-store")
    end

    it "requires box_office permission" do
      scanner = create(:user)
      create(:organization_membership, organization: organization, user: scanner, role: :scanner)
      scanner_headers = auth_headers(scanner).merge("X-Organization-Id" => organization.id.to_s)

      get "/api/v1/organizer/events/#{event.id}/box_office/admission_context", headers: scanner_headers
      expect(response).to have_http_status(:forbidden)
    end
  end

  describe "editor preservation regression" do
    it "event and ticket-type editor round-trip stored mode while admission context derives verify" do
      # Load the actual editor response
      get "/api/v1/organizer/events/#{event.id}", headers: headers
      expect(response).to have_http_status(:ok)
      event_json = response.parsed_body
      tt_json = event_json["ticket_types"].find { |t| t["id"] == ticket_type.id }

      # The editor response shows stored fields
      expect(tt_json["door_check_mode"]).to eq("instant")
      expect(tt_json["door_alert_label"]).to eq("VIP only")

      # Save an unrelated event field
      patch "/api/v1/organizer/events/#{event.id}", params: { max_capacity: 500 }, headers: headers
      expect(response).to have_http_status(:ok)

      # Reload — stored mode survives
      get "/api/v1/organizer/events/#{event.id}", headers: headers
      tt_json = response.parsed_body["ticket_types"].find { |t| t["id"] == ticket_type.id }
      expect(tt_json["door_check_mode"]).to eq("instant")
      expect(tt_json["door_alert_label"]).to eq("VIP only")

      # Save an unrelated ticket-type field
      patch "/api/v1/organizer/events/#{event.id}/ticket_types/#{ticket_type.id}",
        params: { description: "Updated description" }, headers: headers
      expect(response).to have_http_status(:ok)

      # Verify stored mode in DB
      ticket_type.reload
      expect(ticket_type.door_check_mode).to eq("instant")
      expect(ticket_type.door_alert_label).to eq("VIP only")

      # Reload editor — stored fields preserved
      get "/api/v1/organizer/events/#{event.id}", headers: headers
      tt_json = response.parsed_body["ticket_types"].find { |t| t["id"] == ticket_type.id }
      expect(tt_json["door_check_mode"]).to eq("instant")

      # But admission context derives verify
      get "/api/v1/organizer/events/#{event.id}/box_office/admission_context", headers: headers
      row = response.parsed_body["rows"].find { |r| r["ticket_type_id"] == ticket_type.id }
      expect(row["door_check_mode"]).to eq("verify")
      expect(row["door_alert_label"]).to start_with("CHECK ID · 18+")
    end
  end

  describe "cash sell-and-admit refusal for restricted types" do
    let!(:assignment) { create(:event_staff_assignment, event: event, user: user, role: :scanner) }

    it "refuses sell-and-admit without id_check_capable for a restricted type stored as instant" do
      post "/api/v1/organizer/events/#{event.id}/box_office",
        params: {
          line_items: [{ ticket_type_id: ticket_type.id, quantity: 1 }],
          payment_method: "door_cash",
          admit_now: true,
          sales_location: "Door"
        },
        headers: headers.merge("Idempotency-Key" => SecureRandom.uuid)

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to include("door verification")
    end

    it "completes sale unadmitted with stale id_check_capable and returns scan_now" do
      post "/api/v1/organizer/events/#{event.id}/box_office",
        params: {
          line_items: [{ ticket_type_id: ticket_type.id, quantity: 1 }],
          payment_method: "door_cash",
          admit_now: true,
          id_check_capable: true,
          sales_location: "Door"
        },
        headers: headers.merge("Idempotency-Key" => SecureRandom.uuid)

      expect(response).to have_http_status(:created)
      json = response.parsed_body
      expect(json["scan_now"]).to be_present
      expect(json["scan_now"]["message"]).to eq("Scan now · check ID")
      expect(json["admitted_count"]).to eq(0)

      # Order is completed but tickets are NOT checked in
      order = Order.find(json["id"])
      expect(order.status).to eq("completed")
      expect(order.tickets.none?(&:checked_in?)).to be true
    end
  end
end

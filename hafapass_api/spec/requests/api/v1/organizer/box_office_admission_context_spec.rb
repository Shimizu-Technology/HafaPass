# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Box office admission context", type: :request do
  let(:profile) { create(:organizer_profile) }
  let(:organization) { profile.organization }
  let(:event) { create(:event, :published, organizer_profile: profile, age_restriction: :eighteen_plus, starts_at: 1.hour.ago, ends_at: 5.hours.from_now) }
  let(:ticket_type) { create(:ticket_type, event: event, door_check_mode: "instant", door_alert_label: "VIP only", quantity_available: 20) }
  let(:user) { create(:user) }
  let(:headers) { auth_headers(user).merge("X-Organization-Id" => organization.id.to_s) }

  before do
    create(:organization_membership, organization: organization, user: user, role: :manager)
    create(:event_staff_assignment, event: event, user: user, role: :box_office)
    create(:event_staff_assignment, event: event, user: user, role: :scanner)
    ticket_type
  end

  describe "GET admission_context" do
    it "returns derived verify and prefixed age alert for a restricted type stored as instant" do
      get "/api/v1/organizer/events/#{event.id}/box_office/admission_context", headers: headers
      expect(response).to have_http_status(:ok)
      rows = response.parsed_body["rows"]
      row = rows.find { |r| r["ticket_type_id"] == ticket_type.id }
      expect(row).to be_present
      expect(row["door_check_mode"]).to eq("verify")
      expect(row["door_alert_label"]).to eq("CHECK ID · 18+ · VIP only")
      expect(row["restricted"]).to be true
      expect(row["stored_door_check_mode"]).to eq("instant")
      expect(row["stored_door_alert_label"]).to eq("VIP only")
      expect(row["min_age"]).to eq(18)
      expect(row["admissions_per_night"]).to eq(1)
      expect(row).not_to have_key("id_check_capable")
    end

    it "returns stored mode for an unrestricted type" do
      unrestricted_event = create(:event, :published, organizer_profile: profile, age_restriction: :all_ages, starts_at: 1.hour.ago, ends_at: 5.hours.from_now)
      unrestricted_type = create(:ticket_type, event: unrestricted_event, door_check_mode: "instant")
      create(:event_staff_assignment, event: unrestricted_event, user: user, role: :box_office)

      get "/api/v1/organizer/events/#{unrestricted_event.id}/box_office/admission_context", headers: headers
      rows = response.parsed_body["rows"]
      row = rows.find { |r| r["ticket_type_id"] == unrestricted_type.id }
      expect(row["door_check_mode"]).to eq("instant")
      expect(row["restricted"]).to be false
    end

    it "includes age_21_plus alert" do
      event.update!(age_restriction: :twenty_one_plus)
      get "/api/v1/organizer/events/#{event.id}/box_office/admission_context", headers: headers
      row = response.parsed_body["rows"].find { |r| r["ticket_type_id"] == ticket_type.id }
      expect(row["door_alert_label"]).to eq("CHECK ID · 21+ · VIP only")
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
      get "/api/v1/organizer/events/#{event.id}", headers: headers
      tt_json = response.parsed_body["ticket_types"].find { |t| t["id"] == ticket_type.id }
      expect(tt_json["door_check_mode"]).to eq("instant")
      expect(tt_json["door_alert_label"]).to eq("VIP only")

      patch "/api/v1/organizer/events/#{event.id}", params: { max_capacity: 500 }, headers: headers
      expect(response).to have_http_status(:ok)

      get "/api/v1/organizer/events/#{event.id}", headers: headers
      tt_json = response.parsed_body["ticket_types"].find { |t| t["id"] == ticket_type.id }
      expect(tt_json["door_check_mode"]).to eq("instant")
      expect(tt_json["door_alert_label"]).to eq("VIP only")

      patch "/api/v1/organizer/events/#{event.id}/ticket_types/#{ticket_type.id}",
        params: { description: "Updated description" }, headers: headers
      expect(response).to have_http_status(:ok)

      ticket_type.reload
      expect(ticket_type.door_check_mode).to eq("instant")
      expect(ticket_type.door_alert_label).to eq("VIP only")

      get "/api/v1/organizer/events/#{event.id}/box_office/admission_context", headers: headers
      row = response.parsed_body["rows"].find { |r| r["ticket_type_id"] == ticket_type.id }
      expect(row["door_check_mode"]).to eq("verify")
      expect(row["door_alert_label"]).to start_with("CHECK ID · 18+")
    end
  end

  describe "capable cash sell-and-admit" do
    it "admits with valid ID checks and returns no scan_now" do
      scope = [{
        ticket_type_id: ticket_type.id, admission_event_id: event.id, outcome: "ok",
        min_age: 18, rule_version: event.age_rule_version,
        service_day: event.occupancy_day_for(Time.current).iso8601
      }]
      post "/api/v1/organizer/events/#{event.id}/box_office",
        params: {
          line_items: [{ ticket_type_id: ticket_type.id, quantity: 1 }],
          payment_method: "door_cash", admit_now: true, sales_location: "Door",
          id_check_capable: true, id_check_outcome: "ok", id_check_count: 1,
          id_check_scope: scope
        },
        headers: headers.merge("Idempotency-Key" => SecureRandom.uuid)
      expect(response).to have_http_status(:created)
      json = response.parsed_body
      expect(json["scan_now"]).to be_nil
      expect(json["admitted_count"]).to eq(1)
      order = Order.find(json["id"])
      expect(order.tickets.all?(&:checked_in?)).to be true
    end

    it "completes unadmitted when id_check_count is wrong" do
      scope = [{
        ticket_type_id: ticket_type.id, admission_event_id: event.id, outcome: "ok",
        min_age: 18, rule_version: event.age_rule_version,
        service_day: event.occupancy_day_for(Time.current).iso8601
      }]
      post "/api/v1/organizer/events/#{event.id}/box_office",
        params: {
          line_items: [{ ticket_type_id: ticket_type.id, quantity: 2 }],
          payment_method: "door_cash", admit_now: true, sales_location: "Door",
          id_check_capable: true, id_check_outcome: "ok", id_check_count: 1,
          id_check_scope: scope
        },
        headers: headers.merge("Idempotency-Key" => SecureRandom.uuid)
      expect(response).to have_http_status(:created)
      json = response.parsed_body
      expect(json["scan_now"]).to be_present
      expect(json["scan_now"]["message"]).to eq("Scan now · check ID")
      order = Order.find(json["id"])
      expect(order.tickets.none?(&:checked_in?)).to be true
    end
  end

  describe "stored verify type always blocks even with id_check_capable" do
    it "raises 422 for stored verify type" do
      verify_type = create(:ticket_type, event: event, door_check_mode: "verify", quantity_available: 10)
      post "/api/v1/organizer/events/#{event.id}/box_office",
        params: {
          line_items: [{ ticket_type_id: verify_type.id, quantity: 1 }],
          payment_method: "door_cash", admit_now: true, sales_location: "Door",
          id_check_capable: true, id_check_outcome: "ok", id_check_count: 1,
          id_check_scope: [{ ticket_type_id: verify_type.id, outcome: "ok", min_age: 18, rule_version: 1, service_day: Date.current.iso8601 }]
        },
        headers: headers.merge("Idempotency-Key" => SecureRandom.uuid)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to include("door verification")
    end
  end

  describe "pre-upgrade screen refusal" do
    it "refuses admit_now without id_check_capable for a restricted type" do
      post "/api/v1/organizer/events/#{event.id}/box_office",
        params: {
          line_items: [{ ticket_type_id: ticket_type.id, quantity: 1 }],
          payment_method: "door_cash", admit_now: true, sales_location: "Door"
        },
        headers: headers.merge("Idempotency-Key" => SecureRandom.uuid)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to include("door verification")
    end
  end
end

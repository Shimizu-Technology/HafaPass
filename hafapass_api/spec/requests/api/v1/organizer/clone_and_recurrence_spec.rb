require "rails_helper"

RSpec.describe "Api::V1::Organizer::Events Clone & Recurrence", type: :request do
  let(:user) { create(:user, :organizer) }
  let!(:organizer_profile) { create(:organizer_profile, user: user) }
  let(:headers) { auth_headers(user) }
  let!(:event) { create(:event, :published, organizer_profile: organizer_profile, title: "Weekly Mixer") }
  let!(:ticket_type) { create(:ticket_type, event: event, name: "GA", price_cents: 2000, quantity_available: 100, quantity_sold: 15) }
  let!(:promo_code) { create(:promo_code, event: event, code: "SAVE10", discount_type: "percentage", discount_value: 10) }

  describe "POST /api/v1/organizer/events/:id/clone" do
    it "clones the event as a draft with (Copy) suffix" do
      post "/api/v1/organizer/events/#{event.id}/clone", headers: headers

      expect(response).to have_http_status(:created)
      json = JSON.parse(response.body)
      expect(json["title"]).to eq("Weekly Mixer (Copy)")
      expect(json["status"]).to eq("draft")
      expect(json["starts_at"]).to be_nil
      expect(json["ends_at"]).to be_nil
      expect(json["slug"]).not_to eq(event.slug)
    end

    it "clones ticket types with quantity_sold reset to 0" do
      post "/api/v1/organizer/events/#{event.id}/clone", headers: headers

      json = JSON.parse(response.body)
      cloned_tt = json["ticket_types"].first
      expect(cloned_tt["name"]).to eq("GA")
      expect(cloned_tt["price_cents"]).to eq(2000)
      expect(cloned_tt["quantity_available"]).to eq(100)
      expect(cloned_tt["quantity_sold"]).to eq(0)
    end

    it "keeps quantity caps on an undated draft without copying a price window with no anchor" do
      create(:pricing_tier, :time_based, ticket_type: ticket_type, name: "Scheduled price")
      create(:pricing_tier, ticket_type: ticket_type, name: "First 50")

      post "/api/v1/organizer/events/#{event.id}/clone", headers: headers

      expect(response).to have_http_status(:created)
      cloned_event = Event.find(response.parsed_body.fetch("id"))
      expect(cloned_event.ticket_types.sole.pricing_tiers.pluck(:name)).to eq(["First 50"])
    end

    it "clones promo codes with current_uses reset to 0" do
      post "/api/v1/organizer/events/#{event.id}/clone", headers: headers

      cloned_event = Event.order(:created_at).last
      cloned_pc = cloned_event.promo_codes.first
      expect(cloned_pc.code).to eq("SAVE10")
      expect(cloned_pc.current_uses).to eq(0)
    end

    it "does not clone orders" do
      create(:order, event: event, status: :completed)

      post "/api/v1/organizer/events/#{event.id}/clone", headers: headers

      cloned_event = Event.order(:created_at).last
      expect(cloned_event.orders.count).to eq(0)
    end

    it "returns 401 without auth" do
      post "/api/v1/organizer/events/#{event.id}/clone"
      expect(response).to have_http_status(:unauthorized)
    end
  end

  describe "POST /api/v1/organizer/events/:id/generate_recurrences" do
    before do
      event.update!(
        recurrence_rule: "weekly",
        starts_at: 1.week.from_now,
        ends_at: 1.week.from_now + 4.hours
      )
    end

    it "generates recurring events with correct date offsets" do
      post "/api/v1/organizer/events/#{event.id}/generate_recurrences",
        params: { count: 3 }, headers: headers

      expect(response).to have_http_status(:created)
      json = JSON.parse(response.body)
      expect(json["generated_count"]).to eq(3)
      expect(json["events"].length).to eq(3)

      # Check first generated event is 1 week after parent
      first = json["events"].first
      expect(Time.parse(first["starts_at"])).to be_within(1.second).of(event.starts_at + 1.week)
    end

    it "sets recurrence_parent_id on generated events" do
      post "/api/v1/organizer/events/#{event.id}/generate_recurrences",
        params: { count: 2 }, headers: headers

      json = JSON.parse(response.body)
      json["events"].each do |e|
        child = Event.find(e["id"])
        expect(child.recurrence_parent_id).to eq(event.id)
      end
    end

    it "keeps an unlinked recurring pass draft blocked on its saved checklist" do
      night = create(:event, organizer_profile: organizer_profile)
      pass = create(:ticket_type, event: event)
      pass.ticket_type_included_events.create!(included_event: night, position: 0)

      post "/api/v1/organizer/events/#{event.id}/generate_recurrences", params: { count: 1 }, headers: headers

      expect(response).to have_http_status(:created)
      json = response.parsed_body
      expect(json.fetch("warnings")).to include("pass_nights_unlinked")
      expect(json.fetch("events").sole.fetch("publish_checklist")).to include(
        include("code" => "pass_included_nights", "complete" => false, "required_to_publish" => true)
      )
    end

    it "caps at 12 instances" do
      post "/api/v1/organizer/events/#{event.id}/generate_recurrences",
        params: { count: 20 }, headers: headers

      json = JSON.parse(response.body)
      expect(json["generated_count"]).to be <= 12
    end

    it "requires a recurrence rule" do
      event.update!(recurrence_rule: nil)

      post "/api/v1/organizer/events/#{event.id}/generate_recurrences",
        params: { count: 3 }, headers: headers

      expect(response).to have_http_status(:unprocessable_entity)
      json = JSON.parse(response.body)
      expect(json["error"]).to include("recurrence rule")
    end

    it "skips already-generated occurrences on retry and rolls back the entire batch on failure" do
      post "/api/v1/organizer/events/#{event.id}/generate_recurrences",
        params: { count: 2 }, headers: headers
      expect(response).to have_http_status(:created)
      expect(response.parsed_body["generated_count"]).to eq(2)

      # Retrying for 3 creates only the missing 3rd occurrence without duplicating 1 and 2.
      expect {
        post "/api/v1/organizer/events/#{event.id}/generate_recurrences",
          params: { count: 3 }, headers: headers
      }.to change { Event.where(recurrence_parent_id: event.id).count }.by(1)
      expect(response).to have_http_status(:created)
      expect(response.parsed_body["generated_count"]).to eq(1)

      # If a later occurrence returns unpersisted from SetupCopy, none of the new occurrences persist.
      call_number = 0
      allow_any_instance_of(Events::SetupCopy).to receive(:call).and_wrap_original do |original, *args, **kwargs|
        call_number += 1
        if call_number == 2
          bad = Event.new
          bad.errors.add(:ends_at, "must be after starts_at")
          next bad
        end
        original.call(*args, **kwargs)
      end

      expect {
        post "/api/v1/organizer/events/#{event.id}/generate_recurrences",
          params: { count: 5 }, headers: headers
      }.not_to change { Event.where(recurrence_parent_id: event.id).count }
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to include("Ends at must be after starts_at")
    end

    it "uses the source dates reloaded by lock! when generating recurrences" do
      shifted_start = event.starts_at + 1.day
      shifted_end = event.ends_at + 1.day
      allow_any_instance_of(Event).to receive(:lock!).and_wrap_original do |original, *args|
        Event.where(id: event.id).update_all(starts_at: shifted_start, ends_at: shifted_end)
        original.call(*args)
      end

      post "/api/v1/organizer/events/#{event.id}/generate_recurrences",
        params: { count: 1 }, headers: headers
      expect(response).to have_http_status(:created)
      generated_start = Time.parse(response.parsed_body.fetch("events").sole.fetch("starts_at"))
      expect(generated_start).to be_within(1.second).of(shifted_start + 1.week)
    end

    it "respects recurrence_end_date" do
      event.update!(recurrence_end_date: 2.weeks.from_now.to_date)

      post "/api/v1/organizer/events/#{event.id}/generate_recurrences",
        params: { count: 5 }, headers: headers

      json = JSON.parse(response.body)
      # Only 1 event should fit (1 week after parent, within 2-week window)
      expect(json["generated_count"]).to be <= 2
    end
  end
end

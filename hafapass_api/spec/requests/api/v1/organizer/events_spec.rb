require "rails_helper"

RSpec.describe "Api::V1::Organizer::Events", type: :request do
  include ActiveJob::TestHelper
  let(:user) { create(:user, :organizer) }
  let!(:organizer_profile) { create(:organizer_profile, user: user) }
  let(:headers) { auth_headers(user) }

  describe "GET /api/v1/organizer/events" do
    it "loads inventory and site settings in a fixed number of queries as the list grows" do
      4.times do
        event = create(:event, organizer_profile: organizer_profile)
        ticket_type = create(:ticket_type, event: event)
        create(:pricing_tier, ticket_type: ticket_type)
      end
      queries = []
      callback = ->(_name, _started, _finished, _id, payload) {
        queries << payload[:sql] if payload[:sql]&.match?(/FROM "(?:inventory_holds|waitlist_offers|seat_holds|site_settings)"/)
      }
      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
        get "/api/v1/organizer/events", headers: headers
      end
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("events").size).to eq(4)
      expect(queries.grep(/inventory_holds/).size).to be <= 2
      expect(queries.grep(/waitlist_offers/).size).to be <= 2
      expect(queries.grep(/seat_holds/).size).to be <= 2
      expect(queries.grep(/site_settings/).size).to be <= 3
    end
    it "returns the organizer's events" do
      event1 = create(:event, organizer_profile: organizer_profile, title: "Event 1")
      event2 = create(:event, :published, organizer_profile: organizer_profile, title: "Event 2")

      get "/api/v1/organizer/events", headers: headers

      expect(response).to have_http_status(:ok)
      json = JSON.parse(response.body)
      events = json["events"]
      expect(events.length).to eq(2)
      titles = events.map { |e| e["title"] }
      expect(titles).to include("Event 1", "Event 2")
      expect(events.pluck("organization_name").uniq).to eq([organizer_profile.organization.name])
    end

    it "does not return other organizers' events" do
      other_profile = create(:organizer_profile)
      create(:event, organizer_profile: other_profile)
      create(:event, organizer_profile: organizer_profile)

      get "/api/v1/organizer/events", headers: headers

      json = JSON.parse(response.body)
      events = json["events"]
      expect(events.length).to eq(1)
    end

    it "returns 401 without authentication" do
      get "/api/v1/organizer/events"

      expect(response).to have_http_status(:unauthorized)
    end

    it "returns 403 without organizer profile" do
      user_without_profile = create(:user)
      headers = auth_headers(user_without_profile)

      get "/api/v1/organizer/events", headers: headers

      expect(response).to have_http_status(:forbidden)
      json = JSON.parse(response.body)
      expect(json["error"]).to eq("Organization membership required")
    end

    it "orders events by created_at descending" do
      old_event = create(:event, organizer_profile: organizer_profile, created_at: 2.days.ago)
      new_event = create(:event, organizer_profile: organizer_profile, created_at: 1.day.ago)

      get "/api/v1/organizer/events", headers: headers

      json = JSON.parse(response.body)
      events = json["events"]
      expect(events.first["id"]).to eq(new_event.id)
      expect(events.last["id"]).to eq(old_event.id)
    end
  end

  describe "GET /api/v1/organizer/events/:id" do
    it "returns event with ticket types" do
      event = create(:event, organizer_profile: organizer_profile)
      create(:ticket_type, event: event, name: "GA")
      create(:ticket_type, :vip, event: event)

      get "/api/v1/organizer/events/#{event.id}", headers: headers

      expect(response).to have_http_status(:ok)
      json = JSON.parse(response.body)
      expect(json["id"]).to eq(event.id)
      expect(json["ticket_types"].length).to eq(2)
      expect(json["organization_name"]).to eq(organizer_profile.organization.name)
    end

    it "returns 404 for another organizer's event" do
      other_profile = create(:organizer_profile)
      other_event = create(:event, organizer_profile: other_profile)

      get "/api/v1/organizer/events/#{other_event.id}", headers: headers

      expect(response).to have_http_status(:not_found)
    end
  end

  describe "GET /api/v1/organizer/events/summary" do
    let(:organization) { organizer_profile.organization }
    let(:org_headers) { headers.merge("X-Organization-Id" => organization.id.to_s) }
    let!(:live) do
      create(:event, :published, organizer_profile: organizer_profile, title: "Live now",
        starts_at: 1.hour.ago, ends_at: 3.hours.from_now, doors_open_at: 2.hours.ago)
    end
    let!(:soon) { create(:event, :published, organizer_profile: organizer_profile, title: "Soon", starts_at: 3.days.from_now, ends_at: 3.days.from_now + 2.hours) }
    let!(:later) { create(:event, :published, organizer_profile: organizer_profile, title: "Later", starts_at: 10.days.from_now, ends_at: 10.days.from_now + 2.hours) }

    def member_headers(role)
      member = create(:user)
      create(:organization_membership, organization: organization, user: member, role: role)
      [member, auth_headers(member).merge("X-Organization-Id" => organization.id.to_s)]
    end

    def sell_ticket(event)
      ticket_type = create(:ticket_type, event: event, price_cents: 2500)
      order = create(:order, event: event, subtotal_cents: 2500, service_fee_cents: 0, total_cents: 2500)
      item = create(:order_item, order: order, ticket_type: ticket_type, unit_price_cents: 2500,
        subtotal_cents: 2500, fee_cents: 0, organizer_proceeds_cents: 2500)
      create(:ticket, order: order, order_item: item, ticket_type: ticket_type, event: event)
      create(:ticket, :cancelled, order: order, order_item: item, ticket_type: ticket_type, event: event)
      [order, item]
    end

    before do
      create(:event, organizer_profile: organizer_profile, starts_at: 5.days.from_now, ends_at: 5.days.from_now + 2.hours)
      create(:event, organizer_profile: organizer_profile, status: :postponed, starts_at: 6.days.from_now, ends_at: 6.days.from_now + 2.hours)
      create(:event, :past, :published, organizer_profile: organizer_profile)
      order, item = sell_ticket(soon)
      refund = create(:refund, order: order, amount_cents: 1000)
      create(:refund_item, refund: refund, order_item: item, amount_cents: 1000, organizer_proceeds_cents: 1000)
      order.update!(status: :partially_refunded, refund_amount_cents: 1000)
      sell_ticket(later)
      other_event = create(:event, :published, organizer_profile: create(:organizer_profile), starts_at: 1.day.from_now, ends_at: 1.day.from_now + 2.hours)
      create(:ticket, event: other_event, ticket_type: create(:ticket_type, event: other_event))
    end

    it "totals published events that have not ended, tickets, and revenue net of refunds" do
      get "/api/v1/organizer/events/summary", headers: org_headers

      expect(response).to have_http_status(:ok)
      # Live, Soon and Later; the draft, postponed and finished events are excluded.
      expect(response.parsed_body).to include(
        "upcoming_events_count" => 3,
        "tickets_sold" => 2,
        "revenue_cents" => 4000
      )
      expect(response.parsed_body["next_event"]).to include("id" => live.id, "title" => "Live now", "timezone" => live.timezone)
    end

    it "counts a published pass event whose included night extends past its configured ends_at" do
      configured_end = 1.day.ago.change(usec: 0)
      pass_event = create(:event, :published, organizer_profile: organizer_profile, title: "Extended Pass",
        starts_at: 3.days.ago, ends_at: configured_end, doors_open_at: 3.days.ago - 1.hour)
      future_night = create(:event, :published, organizer_profile: organizer_profile, title: "Rescheduled Final Night",
        starts_at: 5.days.from_now, ends_at: 5.days.from_now + 3.hours)
      pass_tt = create(:ticket_type, event: pass_event, name: "Season Pass", price_cents: 0, quantity_available: 10)
      TicketTypeIncludedEvent.create!(ticket_type: pass_tt, included_event: future_night, position: 0)

      get "/api/v1/organizer/events/summary", headers: org_headers

      expect(response).to have_http_status(:ok)
      # Live, Soon, Later, Extended Pass, and Rescheduled Final Night
      expect(response.parsed_body["upcoming_events_count"]).to eq(5)
      # Extended Pass started earliest (3 days ago) and is still active via future_night
      expect(response.parsed_body["next_event"]).to include("id" => pass_event.id, "title" => "Extended Pass")
      expect(pass_event.reload.ends_at).to be_within(1.second).of(configured_end)
    end

    it "gives finance members organization-wide revenue and counts" do
      _member, finance_headers = member_headers(:finance)

      get "/api/v1/organizer/events/summary", headers: finance_headers

      expect(response.parsed_body).to include("upcoming_events_count" => 3, "tickets_sold" => 2, "revenue_cents" => 4000)
    end

    it "hides revenue from marketers" do
      _member, marketer_headers = member_headers(:marketer)

      get "/api/v1/organizer/events/summary", headers: marketer_headers

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include("tickets_sold" => 2)
      expect(response.parsed_body).not_to have_key("revenue_cents")
    end

    it "limits assigned staff to their events and hides money without view_finance" do
      scanner, scanner_headers = member_headers(:scanner)
      create(:event_staff_assignment, organization: organization, event: later, user: scanner, role: :scanner)

      get "/api/v1/organizer/events/summary", headers: scanner_headers

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include("upcoming_events_count" => 1, "tickets_sold" => 1)
      expect(response.parsed_body["next_event"]).to include("id" => later.id)
      expect(response.parsed_body).not_to have_key("revenue_cents")
    end

    it "does not reveal revenue through an event-level manager assignment" do
      staff, staff_headers = member_headers(:box_office)
      create(:event_staff_assignment, organization: organization, event: soon, user: staff, role: :manager)

      get "/api/v1/organizer/events/summary", headers: staff_headers

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include("upcoming_events_count" => 1, "tickets_sold" => 1)
      expect(response.parsed_body).not_to have_key("revenue_cents")
    end

    it "rejects a member of another organization naming this one" do
      outsider = create(:organizer_profile).user

      get "/api/v1/organizer/events/summary", headers: auth_headers(outsider).merge("X-Organization-Id" => organization.id.to_s)

      expect(response).to have_http_status(:forbidden)
    end

    it "requires organization membership" do
      get "/api/v1/organizer/events/summary", headers: auth_headers(create(:user))

      expect(response).to have_http_status(:forbidden)
    end
  end

  describe "POST /api/v1/organizer/events" do
    let(:valid_event_params) do
      {
        title: "New Beach Party",
        description: "A party on the beach",
        short_description: "Beach party!",
        venue_name: "Tumon Bay",
        venue_address: "123 Beach Rd",
        venue_city: "Tumon",
        starts_at: 7.days.from_now.iso8601,
        ends_at: (7.days.from_now + 4.hours).iso8601,
        category: "nightlife",
        age_restriction: "twenty_one_plus",
        max_capacity: 200
      }
    end

    it "creates a draft event" do
      post "/api/v1/organizer/events", params: valid_event_params, headers: headers

      expect(response).to have_http_status(:created)
      json = JSON.parse(response.body)
      expect(json["title"]).to eq("New Beach Party")
      expect(json["status"]).to eq("draft")
      expect(json["venue_name"]).to eq("Tumon Bay")
      expect(json["category"]).to eq("nightlife")
      expect(json["age_restriction"]).to eq("twenty_one_plus")
    end

    it "generates a slug from the title" do
      post "/api/v1/organizer/events", params: valid_event_params, headers: headers

      json = JSON.parse(response.body)
      expect(json["slug"]).to start_with("new-beach-party")
    end

    it "returns 422 with invalid params" do
      post "/api/v1/organizer/events", params: { title: "" }, headers: headers

      expect(response).to have_http_status(:unprocessable_entity)
      json = JSON.parse(response.body)
      expect(json["errors"]).to be_an(Array)
    end

    it "associates event with current organizer" do
      post "/api/v1/organizer/events", params: valid_event_params, headers: headers

      event = Event.last
      expect(event.organizer_profile_id).to eq(organizer_profile.id)
    end

    it "ignores organizer attempts to self-publish or feature an event" do
      post "/api/v1/organizer/events", params: valid_event_params.merge(status: "published", is_featured: true), headers: headers

      expect(response).to have_http_status(:created)
      expect(Event.last).to be_draft
      expect(Event.last.is_featured).to be(false)
    end

    it "interprets datetime-local input in Pacific/Guam" do
      post "/api/v1/organizer/events", params: valid_event_params.merge(
        starts_at: "2026-08-15T19:00", ends_at: "2026-08-15T22:00", timezone: "Pacific/Guam"
      ), headers: headers

      expect(response).to have_http_status(:created)
      expect(Event.last.starts_at).to eq(Time.utc(2026, 8, 15, 9, 0))
    end
  end

  describe "PUT /api/v1/organizer/events/:id" do
    let!(:event) { create(:event, organizer_profile: organizer_profile, title: "Original Title") }

    it "saves and audits page design through event edit permission" do
      ImageUploadReceipt.create!(user: user, organization: event.organization, event: event,
        source_key: "pending/test/page", final_key: "uploads/test/page.webp",
        public_url: "https://storage.invalid/uploads/p.webp", completed_at: Time.current)
      design = { accent: "#123456", gallery: [{ url: "https://storage.invalid/uploads/p.webp", alt: "Stage" }],
        sections: [{ type: "gallery", enabled: true, items: [] }] }
      put "/api/v1/organizer/events/#{event.id}", params: { page_customization: design }, headers: headers, as: :json
      expect(response).to have_http_status(:ok)
      expect(event.reload.page_customization).to include("accent" => "#123456")
      expect(response.parsed_body["page_customization"]["gallery"].first["alt"]).to eq("Stage")
      expect(event.event_changes).to be_empty
      audit = AuditLog.find_by!(auditable: event, action: "event.page_customized")
      expect(audit.actor_user).to eq(user)
      expect(audit.before_data).to eq("page_customization" => {})
      expect(audit.after_data.dig("page_customization", "accent")).to eq("#123456")
      expect(OrderPresenter.call(create(:order, event: event))[:latest_event_change]).to be_nil
      expect(response.parsed_body["seller"]["seller_name"]).to be_present
    end

    it "allows content editors and platform admins to change design" do
      membership = event.organization.organization_memberships.find_by!(user: user)
      membership.update!(role: :marketer)
      put "/api/v1/organizer/events/#{event.id}", params: { page_customization: { accent: "#123456" } }, headers: headers, as: :json
      expect(response).to have_http_status(:ok)
      expect(event.reload.page_customization["accent"]).to eq("#123456")
      user.update!(role: :admin)
      put "/api/v1/organizer/events/#{event.id}", params: { page_customization: { accent: "#654321" } }, headers: headers, as: :json
      expect(response).to have_http_status(:ok)
      expect(event.reload.page_customization["accent"]).to eq("#654321")
    end

    it "rejects invalid page design without persisting or auditing it" do
      put "/api/v1/organizer/events/#{event.id}", params: { page_customization: { accent: "url(javascript:evil)" } }, headers: headers, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(event.reload.page_customization).to eq({})
      expect(event.event_changes).to be_empty
    end

    it "updates the event" do
      put "/api/v1/organizer/events/#{event.id}", params: { title: "Updated Title" }, headers: headers

      expect(response).to have_http_status(:ok)
      json = JSON.parse(response.body)
      expect(json["title"]).to eq("Updated Title")
    end

    it "returns 404 for another organizer's event" do
      other_profile = create(:organizer_profile)
      other_event = create(:event, organizer_profile: other_profile)

      put "/api/v1/organizer/events/#{other_event.id}", params: { title: "Hacked" }, headers: headers

      expect(response).to have_http_status(:not_found)
    end

    it "ignores organizer attempts to change status or curation" do
      put "/api/v1/organizer/events/#{event.id}", params: { status: "published", is_featured: true }, headers: headers

      expect(response).to have_http_status(:ok)
      expect(event.reload).to be_draft
      expect(event.is_featured).to be(false)
    end

    it "requires a buyer-facing reason to reschedule a published event" do
      event.update!(status: :published, published_at: Time.current)
      original_start = event.starts_at

      put "/api/v1/organizer/events/#{event.id}", params: { starts_at: (original_start + 1.hour).iso8601 }, headers: headers

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to include("reason is required")
      expect(event.reload.starts_at).to eq(original_start)
    end

    it "records and notifies a valid published-event reschedule" do
      event.update!(status: :published, published_at: Time.current)
      new_start = event.starts_at + 1.hour

      put "/api/v1/organizer/events/#{event.id}", params: {
        starts_at: new_start.iso8601,
        ends_at: (new_start + 4.hours).iso8601,
        doors_open_at: (new_start - 30.minutes).iso8601,
        change_reason: "Venue requested a later start"
      }, headers: headers

      expect(response).to have_http_status(:ok)
      change = event.reload.event_changes.last
      expect(change).to have_attributes(change_type: "rescheduled", reason: "Venue requested a later start")
      expect(change.notice_dispatch.dispatch_at).to be_within(0.1.seconds).of(change.occurred_at + 10.minutes)
      expect(DispatchEventNoticeJob).to have_been_enqueued.with(change.notice_dispatch.id).at(change.notice_dispatch.dispatch_at)
    end

    it "requires a reason for a venue change and records a venue_changed notice" do
      event.update!(status: :published, published_at: Time.current, venue_name: "Old Hall",
        venue_address: "1 Old Road", venue_city: "Hagåtña")

      put "/api/v1/organizer/events/#{event.id}", params: { venue_name: "New Hall", venue_address: "2 New Road" },
        headers: headers
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to include("reason is required")
      expect(event.reload.venue_name).to eq("Old Hall")

      put "/api/v1/organizer/events/#{event.id}", params: { venue_name: "New Hall", venue_address: "2 New Road",
        venue_city: "Hagåtña", change_reason: "The old hall flooded" }, headers: headers

      expect(response).to have_http_status(:ok)
      change = event.reload.event_changes.sole
      expect(change).to have_attributes(change_type: "venue_changed", reason: "The old hall flooded")
      expect(change.before_data).to include("venue_name" => "Old Hall", "venue_address" => "1 Old Road")
      expect(change.after_data).to include("venue_name" => "New Hall", "venue_address" => "2 New Road")
      expect(change.notice_dispatch.dispatch_at).to be_within(0.1.seconds).of(change.occurred_at + 10.minutes)
      expect(DispatchEventNoticeJob).to have_been_enqueued.with(change.notice_dispatch.id).at(change.notice_dispatch.dispatch_at)
    end

    it "does not treat resubmitted venue details or draft venue edits as buyer-visible changes" do
      event.update!(status: :published, published_at: Time.current, venue_name: "Hall", venue_address: nil, venue_city: "Hagåtña")

      put "/api/v1/organizer/events/#{event.id}", params: { title: "Renamed", venue_name: " Hall ", venue_address: "",
        venue_city: "Hagåtña" }, headers: headers
      expect(response).to have_http_status(:ok)
      expect(event.reload.event_changes).to be_empty

      draft = create(:event, organizer_profile: organizer_profile, venue_name: "Draft Hall")
      put "/api/v1/organizer/events/#{draft.id}", params: { venue_name: "Another Hall" }, headers: headers
      expect(response).to have_http_status(:ok)
      expect(draft.reload.event_changes).to be_empty
    end

    it "commits an urgent reschedule before dispatching any buyer deliveries" do
      event.update!(status: :published, published_at: Time.current)
      orders = [create(:order, event: event), create(:order, event: event, buyer_email: "second@example.invalid")]
      new_start = (event.starts_at + 1.hour).change(usec: 0)

      put "/api/v1/organizer/events/#{event.id}", params: {
        starts_at: new_start.iso8601, ends_at: (new_start + 4.hours).iso8601,
        change_reason: "Fixture reschedule", urgent_notice: true
      }, headers: headers, as: :json

      expect(response).to have_http_status(:ok)
      expect(event.reload.starts_at).to eq(new_start)
      change = event.event_changes.find_by!(change_type: "rescheduled")
      expect(change).to be_urgent
      deliveries = MessageDelivery.where(template: "event_change", event: event)
      expect(deliveries).to be_empty
      expect(DispatchEventNoticeJob).to have_been_enqueued.with(change.notice_dispatch.id).at(:no_wait)
      2.times { DispatchEventNoticeJob.perform_now(change.notice_dispatch.id) }
      expect(deliveries.pluck(:order_id)).to match_array(orders.map(&:id))
    end

    it "rolls the schedule and change back if the notice outbox cannot be written" do
      event.update!(status: :published, published_at: Time.current)
      original_start = event.starts_at
      allow_any_instance_of(EventChange).to receive(:dispatch_notice!).and_raise(StandardError, "outbox unavailable")

      expect {
        put "/api/v1/organizer/events/#{event.id}", params: {
          starts_at: (original_start + 1.hour).iso8601, ends_at: (original_start + 5.hours).iso8601,
          change_reason: "Fixture reschedule"
        }, headers: headers
      }.to raise_error(StandardError, "outbox unavailable")

      expect(event.reload.starts_at).to eq(original_start)
      expect(event.event_changes).to be_empty
      expect(MessageDelivery.where(template: "event_change", event: event)).to be_empty
    end
  end

  describe "DELETE /api/v1/organizer/events/:id" do
    it "deletes the event" do
      event = create(:event, organizer_profile: organizer_profile)

      expect {
        delete "/api/v1/organizer/events/#{event.id}", headers: headers
      }.to change(Event, :count).by(-1)

      expect(response).to have_http_status(:no_content)
    end

    it "returns 404 for another organizer's event" do
      other_profile = create(:organizer_profile)
      other_event = create(:event, organizer_profile: other_profile)

      delete "/api/v1/organizer/events/#{other_event.id}", headers: headers

      expect(response).to have_http_status(:not_found)
      expect(Event.exists?(other_event.id)).to be true
    end

    it "preserves a draft's scanner history and explains how to archive it instead" do
      event = create(:event, organizer_profile: organizer_profile)
      device = create(:scanner_device, event: event, user: user)
      ticket_type = create(:ticket_type, event: event)
      expect(event.orders).to be_empty
      expect(event.tickets).to be_empty

      expect {
        delete "/api/v1/organizer/events/#{event.id}", headers: headers
      }.not_to change(Event, :count)

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to eq(
        "This event has saved history or related records and cannot be deleted. Archive it instead to keep those records."
      )
      expect(event.reload).to be_draft
      expect(device.reload.event_id).to eq(event.id)
      expect(ticket_type.reload.event_id).to eq(event.id)

      post "/api/v1/organizer/events/#{event.id}/archive", headers: headers

      expect(response).to have_http_status(:ok)
      expect(event.reload).to be_archived
      expect(device.reload.event_id).to eq(event.id)
    end
  end

  describe "POST /api/v1/organizer/events/:id/archive" do
    it "refuses to archive a completed event until its statement is finalized" do
      event = create(:event, :completed, organizer_profile: organizer_profile)

      post "/api/v1/organizer/events/#{event.id}/archive", headers: headers

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to include("Finalize this event's statement before archiving it")
      expect(event.reload).to be_completed

      Settlements::Finalizer.call(event: event, actor: user)
      post "/api/v1/organizer/events/#{event.id}/archive", headers: headers

      expect(response).to have_http_status(:ok)
      expect(event.reload).to be_archived
    end
  end

  describe "POST /api/v1/organizer/events/:id/publish" do
    it "publishes a draft event" do
      policy = PolicyRegistry.organizer_agreement
      organizer_profile.update!(verification_status: :verified, verified_at: Time.current, policy_accepted_at: Time.current,
        policy_version: policy[:version], policy_digest: policy[:digest])
      event = create(:event, organizer_profile: organizer_profile)
      create(:ticket_type, :free, event: event, quantity_available: 100)

      post "/api/v1/organizer/events/#{event.id}/publish", headers: headers

      expect(response).to have_http_status(:ok)
      json = JSON.parse(response.body)
      expect(json["status"]).to eq("published")
      expect(json["published_at"]).not_to be_nil
      expect(event.reload.event_state_changes.last.action).to eq("publish")
    end

    it "returns an actionable checklist when publishing prerequisites are incomplete" do
      event = create(:event, organizer_profile: organizer_profile)

      post "/api/v1/organizer/events/#{event.id}/publish", headers: headers

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["publish_checklist"]).to include(
        include("code" => "organizer_verified", "complete" => false),
        include("code" => "tickets", "complete" => false)
      )
    end

    it "requires evidence-backed connected-account readiness for paid events" do
      organizer_profile.update!(verification_status: :verified, verified_at: Time.current,
        policy_accepted_at: Time.current, policy_version: PolicyRegistry.organizer_agreement[:version],
        policy_digest: PolicyRegistry.organizer_agreement[:digest], payout_ready: true)
      event = create(:event, organizer_profile: organizer_profile)
      create(:ticket_type, event: event, price_cents: 2500, quantity_available: 100)

      post "/api/v1/organizer/events/#{event.id}/publish", headers: headers
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["publish_checklist"]).to include(
        include("code" => "payout", "complete" => false)
      )

      create(:connected_account, organization: organizer_profile.organization)
      post "/api/v1/organizer/events/#{event.id}/publish", headers: headers
      expect(response).to have_http_status(:ok)
      expect(event.reload).to be_published
    end

    it "returns 422 for already published events" do
      event = create(:event, :published, organizer_profile: organizer_profile)

      post "/api/v1/organizer/events/#{event.id}/publish", headers: headers

      expect(response).to have_http_status(:unprocessable_entity)
      json = JSON.parse(response.body)
      expect(json["error"]).to include("Cannot publish")
    end

    it "returns 422 for cancelled events" do
      event = create(:event, :cancelled, organizer_profile: organizer_profile)

      post "/api/v1/organizer/events/#{event.id}/publish", headers: headers

      expect(response).to have_http_status(:unprocessable_entity)
    end
  end

  describe "GET /api/v1/organizer/events/:id/stats" do
    let(:event) { create(:event, :published, organizer_profile: organizer_profile) }
    let(:ga_type) { create(:ticket_type, event: event, name: "GA", price_cents: 2500, quantity_available: 100) }
    let(:vip_type) { create(:ticket_type, :vip, event: event, price_cents: 7500, quantity_available: 20) }

    before do
      order1 = create(:order, event: event, subtotal_cents: 5500, service_fee_cents: 0, total_cents: 5500)
      item1 = create(:order_item, order: order1, ticket_type: ga_type, unit_price_cents: 2750, quantity: 2,
        subtotal_cents: 5500, fee_cents: 0, organizer_proceeds_cents: 5500)
      create(:ticket, order: order1, order_item: item1, ticket_type: ga_type, event: event)
      create(:ticket, order: order1, order_item: item1, ticket_type: ga_type, event: event)
      refund = create(:refund, order: order1, amount_cents: 1000)
      create(:refund_item, refund: refund, order_item: item1, amount_cents: 1000,
        organizer_proceeds_cents: 1000)
      order1.update!(status: :partially_refunded, refund_amount_cents: 1000)

      order2 = create(:order, event: event, subtotal_cents: 8000, service_fee_cents: 0, total_cents: 8000)
      item2 = create(:order_item, order: order2, ticket_type: vip_type, unit_price_cents: 8000,
        subtotal_cents: 8000, fee_cents: 0, organizer_proceeds_cents: 8000)
      create(:ticket, order: order2, order_item: item2, ticket_type: vip_type, event: event)

      # Checked-in ticket
      order3 = create(:order, event: event, subtotal_cents: 3000, service_fee_cents: 0, total_cents: 3000)
      item3 = create(:order_item, order: order3, ticket_type: ga_type, unit_price_cents: 3000,
        subtotal_cents: 3000, fee_cents: 0, organizer_proceeds_cents: 3000)
      create(:ticket, :checked_in, order: order3, order_item: item3, ticket_type: ga_type, event: event)

      # Cancelled ticket (shouldn't count)
      order4 = create(:order, event: event, subtotal_cents: 3000, service_fee_cents: 0, total_cents: 3000)
      item4 = create(:order_item, order: order4, ticket_type: ga_type, unit_price_cents: 3000,
        subtotal_cents: 3000, fee_cents: 0, organizer_proceeds_cents: 3000)
      create(:ticket, :cancelled, order: order4, order_item: item4, ticket_type: ga_type, event: event)
    end

    it "returns correct stats" do
      get "/api/v1/organizer/events/#{event.id}/stats", headers: headers

      expect(response).to have_http_status(:ok)
      json = JSON.parse(response.body)
      expect(json["total_tickets_sold"]).to eq(4) # excludes cancelled
      expect(json["total_revenue_cents"]).to eq(18_500)
      expect(json["tickets_checked_in"]).to eq(1)
    end

    it "returns tickets_by_type breakdown" do
      get "/api/v1/organizer/events/#{event.id}/stats", headers: headers

      json = JSON.parse(response.body)
      ga = json["tickets_by_type"].find { |t| t["name"] == "GA" }
      vip = json["tickets_by_type"].find { |t| t["name"] == "VIP" }

      expect(ga["sold"]).to eq(3) # 2 issued + 1 checked_in (excludes cancelled)
      expect(vip["sold"]).to eq(1)
      expect(ga["revenue_cents"]).to eq(10_500)
      expect(vip["revenue_cents"]).to eq(8000)
    end

    it "returns recent_orders" do
      get "/api/v1/organizer/events/#{event.id}/stats", headers: headers

      json = JSON.parse(response.body)
      expect(json["recent_orders"].length).to eq(4)
      expect(json["recent_orders"].first).to have_key("buyer_name")
      expect(json["recent_orders"].first).to have_key("buyer_email")
      expect(json["recent_orders"].first).to have_key("total_cents")
    end
  end

  describe "GET /api/v1/organizer/events/:id/attendees" do
    it "returns attendee list with check-in status" do
      event = create(:event, :published, organizer_profile: organizer_profile)
      tt = create(:ticket_type, event: event)
      order = create(:order, event: event, buyer_name: "John Doe", buyer_email: "john@test.com")
      ticket1 = create(:ticket, order: order, ticket_type: tt, event: event)
      ticket2 = create(:ticket, :checked_in, order: order, ticket_type: tt, event: event)

      get "/api/v1/organizer/events/#{event.id}/attendees", headers: headers

      expect(response).to have_http_status(:ok)
      json = JSON.parse(response.body)
      attendees = json["attendees"]
      expect(attendees.length).to eq(2)
      statuses = attendees.map { |a| a["status"] }
      expect(statuses).to include("issued", "checked_in")
      expect(attendees.first).to have_key("attendee_name")
      expect(attendees.first).not_to have_key("qr_code")
      expect(attendees.first).to have_key("ticket_type")
    end

    it "preloads child_tickets for family pass parents without per-parent N+1 queries when waivers apply" do
      event = create(:event, :published, organizer_profile: organizer_profile)
      night = create(:event, :published, organizer_profile: organizer_profile,
        starts_at: 2.days.from_now, ends_at: 2.days.from_now + 3.hours)
      waiver = create(:event_waiver, event: event, title: "Pass Waiver", version: "1.0", required: true, active: true)
      pass_type = create(:ticket_type, event: event, name: "Family Pass", is_pass: true, admissions_per_night: 2)
      TicketTypeIncludedEvent.create!(ticket_type: pass_type, included_event: night)

      3.times do |idx|
        order = create(:order, event: event, buyer_name: "Family #{idx}", buyer_email: "fam#{idx}@test.com")
        parent = create(:ticket, order: order, ticket_type: pass_type, event: event)
        child1 = create(:ticket, order: order, ticket_type: pass_type, event: night,
          parent_ticket: parent, pass_admission_number: 1)
        create(:ticket, order: order, ticket_type: pass_type, event: night,
          parent_ticket: parent, pass_admission_number: 2)

        next unless idx == 0

        # Cancel admission #1 and sign admission #2 so this pass should resolve to "signed" from preloaded children.
        child1.update!(status: :cancelled, cancelled_at: 1.hour.ago)
        WaiverAcceptance.create!(
          order: order, ticket: parent, event_waiver: waiver, version: waiver.version,
          content_digest: waiver.content_digest, holder_generation: parent.waiver_generation,
          pass_admission_number: 2, accepted_at: Time.current, participant_name: "Family 0",
          signed_name: "Family 0", signing_method: "sign_later_link",
          ip_address: "198.51.100.10", user_agent: "RSpec"
        )
      end

      per_parent_child_queries = []
      callback = lambda do |_name, _start, _finish, _id, payload|
        next if payload[:cached] || payload[:name] == "SCHEMA"
        sql = payload[:sql].to_s
        per_parent_child_queries << sql if sql.match?(/WHERE\b.*"tickets"\."parent_ticket_id"\s*=/i)
      end

      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
        get "/api/v1/organizer/events/#{event.id}/attendees", headers: headers
      end

      expect(response).to have_http_status(:ok)
      attendees = JSON.parse(response.body).fetch("attendees")
      expect(attendees.length).to eq(3)
      expect(attendees.map { |row| row["waiver_status"] }).to contain_exactly("signed", "pending", "pending")
      expect(per_parent_child_queries).to be_empty
    end
  end

  describe "online_door_card_enabled and door_card launch capability" do
    around do |example|
      original_scope = ENV["HAFAPASS_LAUNCH_SCOPE"]
      original_caps = ENV["HAFAPASS_LAUNCH_CAPABILITIES"]
      example.run
    ensure
      original_scope ? ENV["HAFAPASS_LAUNCH_SCOPE"] = original_scope : ENV.delete("HAFAPASS_LAUNCH_SCOPE")
      original_caps ? ENV["HAFAPASS_LAUNCH_CAPABILITIES"] = original_caps : ENV.delete("HAFAPASS_LAUNCH_CAPABILITIES")
    end

    it "returns online_door_card_enabled: true for a published live event even when the Clover door_card capability is off" do
      ENV["HAFAPASS_LAUNCH_SCOPE"] = "general_admission"
      ENV.delete("HAFAPASS_LAUNCH_CAPABILITIES")
      event = create(:event, :published, organizer_profile: organizer_profile, online_door_card_enabled: true)

      get "/api/v1/config"
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("launch_capabilities", "door_card")).to be(false)

      get "/api/v1/organizer/events/#{event.id}", headers: headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include(
        "online_door_card_enabled" => true,
        "live_money_proof_candidate" => false
      )

      get "/api/v1/organizer/events", headers: headers
      expect(response).to have_http_status(:ok)
      row = response.parsed_body.fetch("events").find { |item| item["id"] == event.id }
      expect(row).to include("online_door_card_enabled" => true, "live_money_proof_candidate" => false)
    end

    it "returns online_door_card_enabled: false when live_money_proof_candidate is true" do
      admin = create(:user, :admin)
      proof_event = create(:event, :published, organizer_profile: organizer_profile,
        title: "[LIVE MONEY TEST] Door Card Guard", max_capacity: 1, live_money_proof_candidate: true)

      patch "/api/v1/admin/events/#{proof_event.id}",
        params: { online_door_card_enabled: true },
        headers: auth_headers(admin)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("errors")).to include(
        "Online door card enabled cannot be enabled on a live-money proof candidate"
      )

      # Even if the raw column were forced true in the database, both organizer and admin APIs report false.
      proof_event.update_columns(online_door_card_enabled: true)

      get "/api/v1/organizer/events/#{proof_event.id}", headers: headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include(
        "online_door_card_enabled" => false,
        "live_money_proof_candidate" => true
      )

      get "/api/v1/admin/events", params: { search: "Door Card Guard" }, headers: auth_headers(admin)
      expect(response).to have_http_status(:ok)
      admin_row = response.parsed_body.fetch("events").find { |item| item["id"] == proof_event.id }
      expect(admin_row).to include(
        "online_door_card_enabled" => false,
        "live_money_proof_candidate" => true
      )
    end

    it "keeps door_card (Clover capability) independent when door_card is enabled on an event with online_door_card_enabled off" do
      ENV["HAFAPASS_LAUNCH_SCOPE"] = "general_admission"
      ENV["HAFAPASS_LAUNCH_CAPABILITIES"] = "door_card"
      event = create(:event, :published, organizer_profile: organizer_profile, online_door_card_enabled: false)

      get "/api/v1/config"
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("launch_capabilities", "door_card")).to be(true)

      get "/api/v1/organizer/events/#{event.id}", headers: headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include(
        "online_door_card_enabled" => false,
        "live_money_proof_candidate" => false
      )
    end
  end
end

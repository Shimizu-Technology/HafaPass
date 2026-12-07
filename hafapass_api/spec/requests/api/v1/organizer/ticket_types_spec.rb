# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Organizer TicketTypes pass configuration, sync_pass_holders, stats, and guards", type: :request do
  let(:owner) { create(:user) }
  let(:profile) { create(:organizer_profile, user: owner) }
  let(:org) { profile.organization }
  let(:headers) { auth_headers(owner).merge("X-Organization-Id" => org.id.to_s) }
  let(:pass_event) do
    create(:event, :published, organizer_profile: profile, organization: org,
      title: "Season Pass Event", max_capacity: 50, starts_at: 2.days.from_now, ends_at: 10.days.from_now)
  end
  let(:night_1) do
    create(:event, :published, organizer_profile: profile, organization: org,
      title: "Night 1", max_capacity: 20, starts_at: 2.days.from_now, ends_at: 2.days.from_now + 3.hours)
  end
  let(:night_2) do
    create(:event, :published, organizer_profile: profile, organization: org,
      title: "Night 2", max_capacity: 20, starts_at: 3.days.from_now, ends_at: 3.days.from_now + 3.hours)
  end
  let(:night_3) do
    create(:event, :published, organizer_profile: profile, organization: org,
      title: "Championship Night", max_capacity: 20, starts_at: 4.days.from_now, ends_at: 4.days.from_now + 3.hours)
  end

  before do
    allow(EmailService).to receive(:send_order_confirmation_async)
  end

  it "creates, updates, and returns scanner settings and only scanner-visible preview questions" do
    settings = { door_check_mode: "verify", door_alert_label: "CHECK ID", door_instructions: "Confirm date of birth",
      scanner_show_buyer: true }
    base = "/api/v1/organizer/events/#{pass_event.id}"
    post "#{base}/ticket_types", params: settings.merge(name: "Alumni", price_cents: 0, quantity_available: 30),
      headers: headers, as: :json
    expect(response).to have_http_status(:created)
    expect(response.parsed_body).to include(settings.stringify_keys)
    id = response.parsed_body.fetch("id")
    visible = create(:registration_question, event: pass_event, scope: :ticket, ticket_type_ids: [id], show_on_scanner: true)
    create(:registration_question, event: pass_event, show_on_scanner: false, prompt: "Private question")
    get base, headers: headers
    expect(response.parsed_body.fetch("ticket_types").sole).to include(settings.stringify_keys)
    expect(response.parsed_body.fetch("scanner_questions").sole).to include("id" => visible.id, "scope" => "ticket",
      "ticket_type_ids" => [id], "show_on_scanner" => true)

    patch "#{base}/ticket_types/#{id}", params: { door_check_mode: "instant", door_alert_label: " ", scanner_show_buyer: false },
      headers: headers, as: :json
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to include("door_check_mode" => "instant", "door_alert_label" => nil,
      "scanner_show_buyer" => false, "door_instructions" => "Confirm date of birth")
  end

  describe "POST / PATCH / GET organizer ticket_types with included_event_ids" do
    it "creates, serializes, and updates a multi-night pass preserving included_event_ids order" do
      post "/api/v1/organizer/events/#{pass_event.id}/ticket_types",
        params: {
          name: "All-Tourney Pass",
          price_cents: 5000,
          quantity_available: 30,
          included_event_ids: [night_2.id, night_1.id]
        },
        headers: headers

      expect(response).to have_http_status(:created)
      body = response.parsed_body
      expect(body["is_pass"]).to be(true)
      expect(body["included_event_ids"]).to eq([night_2.id, night_1.id])

      tt_id = body["id"]
      get "/api/v1/organizer/events/#{pass_event.id}/ticket_types", headers: headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.sole).to include("id" => tt_id, "is_pass" => true, "included_event_ids" => [night_2.id, night_1.id])

      # Reorder and add night_3
      patch "/api/v1/organizer/events/#{pass_event.id}/ticket_types/#{tt_id}",
        params: { included_event_ids: [night_1.id, night_2.id, night_3.id] },
        headers: headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["included_event_ids"]).to eq([night_1.id, night_2.id, night_3.id])
      expect(TicketType.find(tt_id).ticket_type_included_events.pluck(:included_event_id, :position)).to eq([
        [night_1.id, 0], [night_2.id, 1], [night_3.id, 2]
      ])

      # Rejects cross-organization event
      other_event = create(:event, :published)
      patch "/api/v1/organizer/events/#{pass_event.id}/ticket_types/#{tt_id}",
        params: { included_event_ids: [night_1.id, other_event.id] },
        headers: headers
      expect(response).to have_http_status(:unprocessable_entity)
      expect(TicketType.find(tt_id).ticket_type_included_events.pluck(:included_event_id)).to eq([night_1.id, night_2.id, night_3.id])
    end

    it "refuses removing an already-linked event once passes have been sold" do
      tt = create(:ticket_type, event: pass_event, name: "Season Pass", price_cents: 5000, quantity_available: 20)
      TicketTypeIncludedEvent.create!(ticket_type: tt, included_event: night_1, position: 0)
      TicketTypeIncludedEvent.create!(ticket_type: tt, included_event: night_2, position: 1)

      Commerce::OrderCreator.call(
        event: pass_event,
        line_items: [{ ticket_type_id: tt.id, quantity: 1 }],
        buyer_email: "buyer@example.com",
        buyer_name: "Buyer",
        payment_required: false
      )

      patch "/api/v1/organizer/events/#{pass_event.id}/ticket_types/#{tt.id}",
        params: { included_event_ids: [night_1.id] },
        headers: headers
      expect(response).to have_http_status(:unprocessable_entity)
      expect(tt.reload.ticket_type_included_events.pluck(:included_event_id)).to eq([night_1.id, night_2.id])
    end

    it "refuses converting a regular GA ticket type with existing sales or active holds into a pass" do
      sold_ga = create(:ticket_type, event: pass_event, name: "GA Sold", price_cents: 1000, quantity_available: 10)
      Commerce::OrderCreator.call(
        event: pass_event,
        line_items: [{ ticket_type_id: sold_ga.id, quantity: 1 }],
        buyer_email: "ga-buyer@example.com",
        buyer_name: "GA Buyer",
        payment_required: false
      )

      patch "/api/v1/organizer/events/#{pass_event.id}/ticket_types/#{sold_ga.id}",
        params: { included_event_ids: [night_1.id] },
        headers: headers
      expect(response).to have_http_status(:unprocessable_entity)
      expect(sold_ga.reload.is_pass?).to be(false)
      expect(sold_ga.ticket_type_included_events).to be_empty

      held_ga = create(:ticket_type, event: pass_event, name: "GA Held", price_cents: 1000, quantity_available: 10)
      pending_order = create(:order, :pending, event: pass_event)
      pending_item = create(:order_item, order: pending_order, ticket_type: held_ga)
      InventoryHold.create!(order: pending_order, order_item: pending_item, event: pass_event, ticket_type: held_ga,
        quantity: 1, expires_at: 10.minutes.from_now)

      patch "/api/v1/organizer/events/#{pass_event.id}/ticket_types/#{held_ga.id}",
        params: { included_event_ids: [night_1.id] },
        headers: headers
      expect(response).to have_http_status(:unprocessable_entity)
      expect(held_ga.reload.is_pass?).to be(false)
      expect(held_ga.ticket_type_included_events).to be_empty
    end

    it "refuses adding a new night to a pass while pass holds are active" do
      tt = create(:ticket_type, event: pass_event, name: "Season Pass", price_cents: 5000, quantity_available: 20)
      TicketTypeIncludedEvent.create!(ticket_type: tt, included_event: night_1, position: 0)
      pending_order = create(:order, :pending, event: pass_event)
      pending_item = create(:order_item, order: pending_order, ticket_type: tt)
      InventoryHold.create!(order: pending_order, order_item: pending_item, event: pass_event, ticket_type: tt,
        quantity: 1, expires_at: 10.minutes.from_now)

      patch "/api/v1/organizer/events/#{pass_event.id}/ticket_types/#{tt.id}",
        params: { included_event_ids: [night_1.id, night_2.id] },
        headers: headers
      expect(response).to have_http_status(:unprocessable_entity)
      expect(tt.reload.ticket_type_included_events.pluck(:included_event_id)).to eq([night_1.id])
    end

    it "forbids an event-scoped manager from attaching or syncing an included event they do not manage" do
      scoped_manager = create(:user)
      create(:organization_membership, organization: org, user: scoped_manager, role: :scanner)
      create(:event_staff_assignment, event: pass_event, organization: org, user: scoped_manager, role: :manager)
      create(:event_staff_assignment, event: night_1, organization: org, user: scoped_manager, role: :manager)
      manager_headers = auth_headers(scoped_manager).merge("X-Organization-Id" => org.id.to_s)

      # Cannot create a pass including night_2 (not managed by scoped_manager)
      post "/api/v1/organizer/events/#{pass_event.id}/ticket_types",
        params: {
          name: "Unauthorized Pass",
          price_cents: 5000,
          quantity_available: 20,
          included_event_ids: [night_1.id, night_2.id]
        },
        headers: manager_headers
      expect(response).to have_http_status(:forbidden)
      expect(pass_event.ticket_types.where(name: "Unauthorized Pass")).to be_empty

      # Can create a pass for night_1 (which they manage), but cannot PATCH to attach night_2
      post "/api/v1/organizer/events/#{pass_event.id}/ticket_types",
        params: {
          name: "Managed Pass",
          price_cents: 5000,
          quantity_available: 20,
          included_event_ids: [night_1.id]
        },
        headers: manager_headers
      expect(response).to have_http_status(:created)
      pass_id = response.parsed_body.fetch("id")

      patch "/api/v1/organizer/events/#{pass_event.id}/ticket_types/#{pass_id}",
        params: { included_event_ids: [night_1.id, night_2.id] },
        headers: manager_headers
      expect(response).to have_http_status(:forbidden)
      expect(TicketType.find(pass_id).ticket_type_included_events.pluck(:included_event_id)).to eq([night_1.id])

      # Owner adds night_2; scoped_manager cannot run sync_pass_holders because they lack manage_inventory on night_2
      patch "/api/v1/organizer/events/#{pass_event.id}/ticket_types/#{pass_id}",
        params: { included_event_ids: [night_1.id, night_2.id] },
        headers: headers
      expect(response).to have_http_status(:ok)

      post "/api/v1/organizer/events/#{pass_event.id}/ticket_types/#{pass_id}/sync_pass_holders",
        headers: manager_headers
      expect(response).to have_http_status(:forbidden)
    end

    it "retries PATCH update when existing included events change before locks are acquired" do
      tt = create(:ticket_type, event: pass_event, name: "Season Pass", price_cents: 5000, quantity_available: 20)
      TicketTypeIncludedEvent.create!(ticket_type: tt, included_event: night_1, position: 0)
      TicketTypeIncludedEvent.create!(ticket_type: tt, included_event: night_2, position: 1)

      stale_read_done = false
      locked_batches = []
      allow_any_instance_of(TicketType).to receive(:included_events).and_wrap_original do |original|
        if !stale_read_done
          stale_read_done = true
          Event.where(id: night_1.id)
        else
          original.call
        end
      end
      allow(Passes::Locking).to receive(:lock_events!).and_wrap_original do |original, events|
        result = original.call(events)
        locked_batches << result.map(&:id)
        result
      end

      patch "/api/v1/organizer/events/#{pass_event.id}/ticket_types/#{tt.id}",
        params: { name: "Renamed Season Pass" },
        headers: headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["name"]).to eq("Renamed Season Pass")
      expect(locked_batches).to eq([
        [pass_event.id, night_1.id].sort,
        [pass_event.id, night_1.id, night_2.id].sort
      ])
    end
  end

  describe "POST /api/v1/organizer/events/:event_id/ticket_types/:id/sync_pass_holders" do
    let!(:pass_tt) do
      tt = create(:ticket_type, event: pass_event, name: "Season Pass", price_cents: 5000, quantity_available: 20)
      TicketTypeIncludedEvent.create!(ticket_type: tt, included_event: night_1, position: 0)
      tt.reload
    end

    it "idempotently backfills newly added nights, audits the action, and rolls back atomically on insufficient capacity" do
      order1 = Commerce::OrderCreator.call(
        event: pass_event,
        line_items: [{ ticket_type_id: pass_tt.id, quantity: 2 }],
        buyer_email: "fan1@example.com",
        buyer_name: "Fan 1",
        payment_required: false
      ).order
      expect(order1.tickets.where(event: night_1).count).to eq(2)

      # Add night_2 (capacity 20) and night_3 (capacity 1 -> insufficient for 2 pass holders!)
      night_3.update!(max_capacity: 1)
      patch "/api/v1/organizer/events/#{pass_event.id}/ticket_types/#{pass_tt.id}",
        params: { included_event_ids: [night_1.id, night_2.id, night_3.id] },
        headers: headers
      expect(response).to have_http_status(:ok)

      # Sync fails with 422 and ZERO partial issuance on night_2 OR night_3
      post "/api/v1/organizer/events/#{pass_event.id}/ticket_types/#{pass_tt.id}/sync_pass_holders", headers: headers
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to include("Championship Night")
      expect(Ticket.where(event: night_2).count).to eq(0)
      expect(Ticket.where(event: night_3).count).to eq(0)

      # Raise night_3 capacity -> sync succeeds and creates 4 missing child tickets (2 on night_2 + 2 on night_3)
      night_3.update!(max_capacity: 5)
      post "/api/v1/organizer/events/#{pass_event.id}/ticket_types/#{pass_tt.id}/sync_pass_holders", headers: headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include(
        "ticket_type_id" => pass_tt.id,
        "parent_ticket_count" => 2,
        "issued_ticket_count" => 4
      )
      expect(Ticket.where(event: night_2).count).to eq(2)
      expect(Ticket.where(event: night_3).count).to eq(2)
      expect(AuditLog.where(action: "ticket_type.pass_holders_synced", auditable: pass_tt).count).to eq(1)

      # Re-running is idempotent (0 newly issued)
      post "/api/v1/organizer/events/#{pass_event.id}/ticket_types/#{pass_tt.id}/sync_pass_holders", headers: headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["issued_ticket_count"]).to eq(0)
    end

    it "forbids staff without manage_inventory or manage_events" do
      scanner = create(:user)
      create(:organization_membership, organization: org, user: scanner, role: :scanner)
      create(:event_staff_assignment, event: pass_event, organization: org, user: scanner, role: :scanner)
      scanner_headers = auth_headers(scanner).merge("X-Organization-Id" => org.id.to_s)

      post "/api/v1/organizer/events/#{pass_event.id}/ticket_types/#{pass_tt.id}/sync_pass_holders", headers: scanner_headers
      expect(response).to have_http_status(:forbidden)
    end
  end

  describe "Buyer cancel_ticket guard, admissions search, and organizer summary/stats" do
    let!(:pass_tt) do
      tt = create(:ticket_type, event: pass_event, name: "Season Pass", price_cents: 0, quantity_available: 20)
      TicketTypeIncludedEvent.create!(ticket_type: tt, included_event: night_1, position: 0)
      TicketTypeIncludedEvent.create!(ticket_type: tt, included_event: night_2, position: 1)
      tt.reload
    end
    let!(:night_1_tt) { create(:ticket_type, event: night_1, name: "Night 1 GA", price_cents: 1000, quantity_available: 10) }

    it "blocks single-night cancellation, hides pass parents from search, and reports accurate summary & stats" do
      buyer = create(:user)
      pass_order = Commerce::OrderCreator.call(
        event: pass_event,
        user: buyer,
        line_items: [{ ticket_type_id: pass_tt.id, quantity: 1 }],
        buyer_email: buyer.email,
        buyer_name: "Pass Holder",
        payment_required: false
      ).order
      night_1_child = pass_order.tickets.find_by!(event: night_1)

      # Buyer cannot cancel a single night child ticket
      parent_pass = pass_order.tickets.find_by!(parent_ticket_id: nil)
      post "/api/v1/orders/#{pass_order.id}/tickets/#{night_1_child.id}/cancel", headers: auth_headers(buyer)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to eq("Multi-night pass tickets cannot be cancelled one night at a time")
      expect(parent_pass.reload).to be_issued
      expect(night_1_child.reload).to be_issued

      # Also sell 1 direct ticket on night_1 and check in the pass child
      Commerce::OrderCreator.call(
        event: night_1,
        line_items: [{ ticket_type_id: night_1_tt.id, quantity: 1 }],
        buyer_email: "daily@example.com",
        buyer_name: "Daily Guest",
        payment_required: false
      )
      night_1_child.check_in!

      # Once any night has been admitted, cancelling the free parent pass is rejected
      post "/api/v1/orders/#{pass_order.id}/tickets/#{parent_pass.id}/cancel", headers: auth_headers(buyer)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to match(/already been used/i)
      expect(parent_pass.reload).to be_issued

      # Admissions search hides pass parent on pass_event, shows pass child on night_1
      get "/api/v1/organizer/events/#{pass_event.id}/admissions/search", params: { q: "Pass Holder" }, headers: headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to be_empty

      get "/api/v1/organizer/events/#{night_1.id}/admissions/search", params: { q: "Pass Holder" }, headers: headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.map { |t| t["id"] }).to eq([night_1_child.id])

      # Summary excludes pass children: 1 parent pass + 1 direct night ticket = 2
      get "/api/v1/organizer/events/summary", headers: headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["tickets_sold"]).to eq(2)

      # Night 1 stats: total_tickets_sold = 1 direct, tickets_checked_in = 1 (pass child), pass_tickets summary populated
      get "/api/v1/organizer/events/#{night_1.id}/stats", headers: headers
      expect(response).to have_http_status(:ok)
      stats = response.parsed_body
      expect(stats["total_tickets_sold"]).to eq(1)
      expect(stats["tickets_checked_in"]).to eq(1)
      expect(stats["pass_tickets"]).to eq(
        "eligible" => 1,
        "checked_in" => 1,
        "by_type" => [
          { "name" => "Season Pass", "eligible" => 1, "checked_in" => 1, "revenue_cents" => 0 }
        ]
      )
    end
  end

  describe "included_events query count" do
    def pass_with_nights(name, nights)
      create(:ticket_type, event: pass_event, name: name, price_cents: 0, is_pass: true, quantity_available: 20).tap do |tt|
        nights.each_with_index do |night, index|
          TicketTypeIncludedEvent.create!(ticket_type: tt, included_event: night, position: index)
        end
      end
    end

    def event_queries
      queries = []
      callback = lambda do |_name, _start, _finish, _id, payload|
        queries << payload[:sql] if payload[:sql].match?(/FROM "events"/) && !payload[:name].to_s.match?(/SCHEMA/)
      end
      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { yield }
      queries.size
    end

    it "loads included events in one batch on show regardless of how many nights the pass has" do
      one = pass_with_nights("One Night Pass", [night_1])
      three = pass_with_nights("Three Night Pass", [night_1, night_2, night_3])
      base = "/api/v1/organizer/events/#{pass_event.id}/ticket_types"

      get "#{base}/#{one.id}", headers: headers # warm shared per-request lookups
      one_night_queries = event_queries { get "#{base}/#{one.id}", headers: headers }
      three_night_queries = event_queries { get "#{base}/#{three.id}", headers: headers }

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("included_events").map { |row| row["title"] }).to eq(["Night 1", "Night 2", "Championship Night"])
      expect(three_night_queries).to eq(one_night_queries)
    end

    it "keeps the index preload and does not add a per-night query" do
      pass_with_nights("Three Night Pass", [night_1, night_2, night_3])
      base = "/api/v1/organizer/events/#{pass_event.id}/ticket_types"
      get base, headers: headers
      three_night_queries = event_queries { get base, headers: headers }
      pass_with_nights("Another Pass", [night_1, night_2])
      more_queries = event_queries { get base, headers: headers }

      expect(response.parsed_body.sum { |row| row.fetch("included_events").size }).to eq(5)
      expect(more_queries).to eq(three_night_queries)
    end
  end
end

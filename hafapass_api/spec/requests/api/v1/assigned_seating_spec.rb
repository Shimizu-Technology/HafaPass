require "rails_helper"

RSpec.describe "Assigned seating APIs", type: :request do
  let(:user) { create(:user, :organizer) }
  let(:profile) { create(:organizer_profile, user: user) }
  let(:organization) { profile.organization }
  let(:venue) { create(:venue) }
  let(:event) do
    create(:event, :published, organizer_profile: profile, organization: organization, venue: venue,
      starts_at: 5.days.from_now, max_capacity: 4)
  end
  let!(:ticket_type) { create(:ticket_type, event: event, quantity_available: 4) }
  let(:headers) { auth_headers(user) }

  def create_layout
    post "/api/v1/organizer/venue_layouts", headers: headers, params: {
      venue_id: venue.id,
      name: "Guam Museum Hall",
      publish: true,
      price_zones: [{ name: "Main", code: "MAIN", color: "#2563EB" }],
      sections: [{
        name: "Orchestra",
        code: "ORCH",
        rows: [{
          label: "A",
          seats: [
            { label: "1", position: 1, price_zone_code: "MAIN" },
            { label: "2", position: 2, price_zone_code: "MAIN" }
          ]
        }]
      }]
    }
    response.parsed_body
  end

  it "creates a reusable layout, activates it, and serves a buyer-safe seat map" do
    layout = create_layout
    expect(response).to have_http_status(:created)
    zone_id = layout.fetch("price_zones").first.fetch("id")

    post "/api/v1/organizer/events/#{event.id}/seating", headers: headers, params: {
      venue_layout_id: layout.fetch("id"),
      zone_ticket_types: { zone_id => ticket_type.id }
    }
    expect(response).to have_http_status(:created)
    expect(response.parsed_body.dig("sections", 0, "rows", 0, "seats").length).to eq(2)

    get "/api/v1/events/#{event.slug}/seating"
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.to_json).not_to include("buyer_email", "attendee_name", "token_digest")
  end

  it "holds and releases a seat using only the high-entropy bearer token" do
    layout = create_layout
    zone_id = layout.fetch("price_zones").first.fetch("id")
    post "/api/v1/organizer/events/#{event.id}/seating", headers: headers,
      params: { venue_layout_id: layout.fetch("id"), zone_ticket_types: { zone_id => ticket_type.id } }
    seats = response.parsed_body.dig("sections", 0, "rows", 0, "seats").pluck("id")
    event_seat_id = seats.first

    statements = []
    under_event_lock = []
    recording_lock = false
    recorder = lambda do |*_, payload|
      sql = payload[:sql]
      next if payload[:cached] || payload[:name] == "SCHEMA"

      statements << sql
      if sql.match?(/\ACOMMIT/i)
        recording_lock = false
      elsif recording_lock
        under_event_lock << sql
      elsif sql.match?(/FROM "events".*FOR (?:NO KEY )?UPDATE/i)
        recording_lock = true
      end
    end
    ActiveSupport::Notifications.subscribed(recorder, "sql.active_record") do
      post "/api/v1/events/#{event.slug}/seat_holds",
        params: { event_seat_ids: [event_seat_id], accessibility_attested: false }
    end
    expect(response).to have_http_status(:created)
    # Plain bearer holds take Rank 2 event FOR NO KEY UPDATE before Rank 5 ticket types, with no organization row lock.
    expect(statements.grep(/FROM "organizations".*FOR (?:NO KEY UPDATE|KEY SHARE|UPDATE)/i)).to be_empty
    event_locks = statements.grep(/FROM "events".*FOR (?:NO KEY UPDATE|KEY SHARE|UPDATE)/i)
    expect(event_locks.length).to eq(1)
    expect(event_locks.first).to match(/FOR NO KEY UPDATE/i)
    event_lock_index = statements.index { |sql| sql.match?(/FROM "events".*FOR NO KEY UPDATE/i) }
    type_lock_index = statements.index { |sql| sql.match?(/FROM "ticket_types".*FOR NO KEY UPDATE/i) }
    expect(event_lock_index).to be < type_lock_index
    expect(under_event_lock.length).to be_between(1, 40), "first bearer hold took #{under_event_lock.length} statements under event lock"

    held_at = SeatHoldSession.last.created_at
    expect(event.reload.first_stock_reserved_at).to eq(held_at)
    expect(ticket_type.reload.first_stock_reserved_at).to eq(held_at)
    expect(RegistrationStockHistory.historical_reservation_at(event)).to eq(held_at)
    expect(SeatAuditEvent.where(event: event, action: "seat_hold.created")).to exist
    token = response.parsed_body.fetch("token")
    expect(token.length).to be >= 40
    expect(SeatHoldSession.last.token_digest).not_to eq(token)

    # Once stamped, a subsequent bearer hold takes no organization lock and writes no event or ticket-type stamp updates.
    second_statements = []
    second_under_event_lock = []
    recording_second = false
    second_recorder = lambda do |*_, payload|
      sql = payload[:sql]
      next if payload[:cached] || payload[:name] == "SCHEMA"

      second_statements << sql
      if sql.match?(/\ACOMMIT/i)
        recording_second = false
      elsif recording_second
        second_under_event_lock << sql
      elsif sql.match?(/FROM "events".*FOR (?:NO KEY )?UPDATE/i)
        recording_second = true
      end
    end
    ActiveSupport::Notifications.subscribed(second_recorder, "sql.active_record") do
      post "/api/v1/events/#{event.slug}/seat_holds",
        params: { event_seat_ids: [seats.second], accessibility_attested: false }
    end
    expect(response).to have_http_status(:created)
    expect(second_statements.grep(/FROM "organizations".*FOR (?:NO KEY UPDATE|KEY SHARE|UPDATE)/i)).to be_empty
    expect(second_statements.grep(/FROM "events".*FOR NO KEY UPDATE/i).length).to eq(1)
    expect(second_statements.grep(/\bUPDATE "(events|ticket_types)"/i)).to be_empty
    expect(second_under_event_lock.length).to be_between(1, 39), "repeat bearer hold took #{second_under_event_lock.length} statements under event lock"
    expect(second_under_event_lock.length).to be < under_event_lock.length

    delete "/api/v1/events/#{event.slug}/seat_holds", params: { token: token }
    expect(response).to have_http_status(:ok)
    expect(SeatHoldSession.find_by!(token_digest: Digest::SHA256.hexdigest(token))).to be_status_released
  end

  it "admits public seat holds and lets an active pre-enable hold finish checkout" do
    ticket_type.update!(price_cents: 0)
    layout = create_layout
    zone_id = layout.fetch("price_zones").first.fetch("id")
    post "/api/v1/organizer/events/#{event.id}/seating", headers: headers,
      params: { venue_layout_id: layout.fetch("id"), zone_ticket_types: { zone_id => ticket_type.id } }
    seats = response.parsed_body.dig("sections", 0, "rows", 0, "seats").pluck("id")
    path = "/api/v1/events/#{event.slug}/seat_holds"
    post path, params: { event_seat_ids: [seats.first] }
    expect(response).to have_http_status(:created)
    pre_enable_token = response.parsed_body.fetch("token")

    patch "/api/v1/admin/events/#{event.id}/waiting_room", headers: auth_headers(create(:user, :admin)),
      params: { enabled: true, admissions_per_second: 3 }, as: :json
    expect(response).to have_http_status(:ok), response.body
    statements = []
    recorder = ->(*args) { statements << args.last[:sql] }
    ActiveSupport::Notifications.subscribed(recorder, "sql.active_record") do
      post path, params: { event_seat_ids: [seats.last], source: "box_office" }, as: :json
    end
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body).to include("code" => "waiting_room_required")
    expect(statements.grep(/FOR (?:NO KEY )?UPDATE/i)).to be_empty

    post "/api/v1/events/#{event.slug}/waiting_room", headers: { "X-Waiting-Room-Id" => "a" * 64 }
    token = response.parsed_body.fetch("admission_token")
    post path, params: { event_seat_ids: [seats.last], waiting_room_token: token }, as: :json
    expect(response).to have_http_status(:created), response.body
    expect(CheckoutWaitingRoomEntry.sole.consumed_at).to be_nil

    ga_type = create(:ticket_type, :free, event: event, quantity_available: 1)
    post "/api/v1/orders", params: { event_id: event.id, buyer_name: "Buyer", buyer_email: "seat@example.invalid",
      seat_hold_token: pre_enable_token, terms_accepted: true, terms_version: PolicyRegistry.buyer_terms[:version],
      line_items: [{ ticket_type_id: ticket_type.id, quantity: 1 }, { ticket_type_id: ga_type.id, quantity: 1 }] }, as: :json
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body).to include("code" => "waiting_room_required")
    expect(event.orders).to be_empty

    post "/api/v1/orders", params: { event_id: event.id, buyer_name: "Buyer", buyer_email: "seat@example.invalid",
      seat_hold_token: pre_enable_token, terms_accepted: true, terms_version: PolicyRegistry.buyer_terms[:version],
      line_items: [{ ticket_type_id: ticket_type.id, quantity: 1 }] }, as: :json
    expect(response).to have_http_status(:created), response.body
    expect(event.orders.sole.tickets.sole.event_seat_id).to eq(seats.first)
  end

  it "lets assigned box-office staff reserve and sell seats while the room is on" do
    layout = create_layout
    zone_id = layout.fetch("price_zones").first.fetch("id")
    post "/api/v1/organizer/events/#{event.id}/seating", headers: headers,
      params: { venue_layout_id: layout.fetch("id"), zone_ticket_types: { zone_id => ticket_type.id } }
    seat_id = response.parsed_body.dig("sections", 0, "rows", 0, "seats", 0, "id")
    patch "/api/v1/admin/events/#{event.id}/waiting_room", headers: auth_headers(create(:user, :admin)),
      params: { enabled: true, admissions_per_second: 3 }, as: :json
    expect(response).to have_http_status(:ok), response.body

    staff = create(:user)
    create(:organization_membership, organization: organization, user: staff, role: :box_office)
    path = "/api/v1/events/#{event.slug}/seat_holds"
    hold = { event_seat_ids: [seat_id], source: "box_office" }
    post path, headers: auth_headers(staff), params: hold, as: :json
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body).to include("code" => "waiting_room_required")

    create(:event_staff_assignment, organization: organization, event: event, user: staff, role: :box_office)
    post path, headers: auth_headers(staff), params: hold, as: :json
    expect(response).to have_http_status(:created), response.body
    expect(SeatHoldSession.sole).to have_attributes(user: staff, source: "box_office")

    post "/api/v1/organizer/events/#{event.id}/box_office",
      headers: auth_headers(staff).merge("Idempotency-Key" => SecureRandom.uuid),
      params: { seat_hold_token: response.parsed_body.fetch("token"), payment_method: "door_cash",
        line_items: [{ ticket_type_id: ticket_type.id, quantity: 1 }] }, as: :json
    expect(response).to have_http_status(:created), response.body
    expect(event.orders.sole.tickets.sole.event_seat_id).to eq(seat_id)
    expect(CheckoutWaitingRoomEntry.count).to eq(0)
  end

  it "refuses to release a seat session after checkout has claimed it" do
    layout = create_layout
    zone_id = layout.fetch("price_zones").first.fetch("id")
    post "/api/v1/organizer/events/#{event.id}/seating", headers: headers,
      params: { venue_layout_id: layout.fetch("id"), zone_ticket_types: { zone_id => ticket_type.id } }
    event_seat_id = response.parsed_body.dig("sections", 0, "rows", 0, "seats", 0, "id")
    post "/api/v1/events/#{event.slug}/seat_holds", params: { event_seat_ids: [event_seat_id] }
    token = response.parsed_body.fetch("token")
    order = create(:order, :pending, event: event, expires_at: 10.minutes.from_now)
    item = create(:order_item, order: order, ticket_type: ticket_type)
    session = Seating::SessionLifecycle.claim!(token: token, event: event, order: order, order_items: [item])

    delete "/api/v1/events/#{event.slug}/seat_holds", params: { token: token }

    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body.fetch("error")).to match(/already been used for checkout/)
    expect(session.reload).to be_status_claimed
    expect(order.reload).to be_pending
  end

  it "does not let another authenticated user release an owned hold" do
    layout = create_layout
    zone_id = layout.fetch("price_zones").first.fetch("id")
    post "/api/v1/organizer/events/#{event.id}/seating", headers: headers,
      params: { venue_layout_id: layout.fetch("id"), zone_ticket_types: { zone_id => ticket_type.id } }
    event_seat_id = response.parsed_body.dig("sections", 0, "rows", 0, "seats", 0, "id")
    post "/api/v1/events/#{event.slug}/seat_holds", headers: headers, params: { event_seat_ids: [event_seat_id] }
    token = response.parsed_body.fetch("token")
    session = SeatHoldSession.last

    delete "/api/v1/events/#{event.slug}/seat_holds", headers: auth_headers(create(:user)), params: { token: token }

    expect(response).to have_http_status(:not_found)
    expect(session.reload).to be_status_active
  end

  it "requires inventory permission for organizer seating controls" do
    layout = create_layout
    zone_id = layout.fetch("price_zones").first.fetch("id")
    post "/api/v1/organizer/events/#{event.id}/seating", headers: headers,
      params: { venue_layout_id: layout.fetch("id"), zone_ticket_types: { zone_id => ticket_type.id } }
    expect(response).to have_http_status(:created)

    marketer = create(:user)
    create(:organization_membership, organization: organization, user: marketer, role: :marketer)
    post "/api/v1/organizer/events/#{event.id}/seating/suspend",
      headers: auth_headers(marketer), params: { reason: "Unauthorized test" }

    expect(response).to have_http_status(:forbidden)
    expect(event.reload.organizer_sales_suspended_at).to be_nil
  end

  def create_accessible_layout(companion_group:)
    post "/api/v1/organizer/venue_layouts", headers: headers, params: {
      venue_id: venue.id, name: "Accessible hall", publish: true,
      price_zones: [{ name: "Main", code: "MAIN", color: "#2563EB" }],
      sections: [{ name: "Main floor", code: "MAIN", rows: [{ label: "A", seats: [
        { label: "1", position: 0, price_zone_code: "MAIN", accessibility_kind: "wheelchair", companion_group: "front-1" },
        { label: "2", position: 1, price_zone_code: "MAIN", accessibility_kind: "companion", companion_group: companion_group }
      ] }] }]
    }
    expect(response).to have_http_status(:created)
    response.parsed_body
  end

  it "activates a generated layout whose wheelchair space has a companion seat" do
    layout = create_accessible_layout(companion_group: "front-1")

    post "/api/v1/organizer/events/#{event.id}/seating", headers: headers, params: {
      venue_layout_id: layout.fetch("id"), zone_ticket_types: { layout.dig("price_zones", 0, "id") => ticket_type.id }
    }

    expect(response).to have_http_status(:created)
  end

  it "refuses a published layout whose wheelchair space has no companion seat" do
    layout = create_accessible_layout(companion_group: "front-9")

    post "/api/v1/organizer/events/#{event.id}/seating", headers: headers, params: {
      venue_layout_id: layout.fetch("id"), zone_ticket_types: { layout.dig("price_zones", 0, "id") => ticket_type.id }
    }

    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body.fetch("error"))
      .to eq("This layout has 1 wheelchair space without a companion seat: Main floor · Row A · Seat 1. " \
        "Give each wheelchair space a companion seat in the same companion group, then publish the layout again.")
    expect(event.reload.event_seating_configuration).to be_nil
    expect(ticket_type.reload.quantity_available).to eq(4)
  end

  it "rejects malformed zone mappings before they reach seating configuration" do
    layout = create_layout

    post "/api/v1/organizer/events/#{event.id}/seating", headers: headers, params: {
      venue_layout_id: layout.fetch("id"),
      zone_ticket_types: { "not-a-zone" => ticket_type.id }
    }

    expect(response).to have_http_status(:bad_request)
    expect(event.reload.event_seating_configuration).to be_nil
  end

  it "audits emergency sales suspension and resumption" do
    post "/api/v1/organizer/events/#{event.id}/seating/suspend", headers: headers, params: { reason: "Venue evacuation" }
    expect(response).to have_http_status(:ok)
    expect(event.reload.organizer_sales_suspension_reason).to eq("Venue evacuation")

    post "/api/v1/organizer/events/#{event.id}/seating/resume", headers: headers
    expect(response).to have_http_status(:ok)
    expect(event.reload.organizer_sales_suspended_at).to be_nil
    expect(event.seat_audit_events.pluck(:action)).to eq(["seating.organizer_sales_suspended", "seating.organizer_sales_resumed"])
    rows = AuditLog.where(event: event, action: %w[seating.organizer_sales_suspended seating.organizer_sales_resumed]).order(:id)
    expect(rows.pluck(:action)).to eq(%w[seating.organizer_sales_suspended seating.organizer_sales_resumed])
    expect(rows.pluck(:organization_id).uniq).to eq([organization.id])
    expect(rows.pluck(:actor_user_id).uniq).to eq([user.id])
  end
  it "rolls back the organizer pause and seat ledger when central auditing fails" do
    allow(AuditLogger).to receive(:record!).and_call_original
    allow(AuditLogger).to receive(:record!).with(hash_including(action: "seating.organizer_sales_suspended"))
      .and_raise(AuditLogger::WriteError)
    expect do
      post "/api/v1/organizer/events/#{event.id}/seating/suspend", headers: headers, params: { reason: "Fixture pause" }
    end.to raise_error(AuditLogger::WriteError)
    expect(event.reload.organizer_sales_suspended_at).to be_nil
    expect(event.seat_audit_events).to be_empty
  end
end

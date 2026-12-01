# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Checkout waiting rooms", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:event) { create(:event, :published, starts_at: 4.days.from_now, max_capacity: 20) }
  let(:ticket_type) { create(:ticket_type, :free, event: event, quantity_available: 20) }
  let(:admin) { create(:user, :admin) }
  let(:public_path) { "/api/v1/events/#{event.slug}/waiting_room" }
  let(:admin_path) { "/api/v1/admin/events/#{event.id}/waiting_room" }

  def configure(enabled: true, rate: 3)
    ticket_type
    patch admin_path, params: { enabled: enabled, admissions_per_second: rate }, headers: auth_headers(admin), as: :json
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body
  end

  def visit(visitor, join: false)
    headers = { "X-Waiting-Room-Id" => visitor.to_s(16).rjust(64, "0") }
    join ? post(public_path, headers: headers) : get(public_path, headers: headers)
    expect(response).to have_http_status(:ok), response.body
    expect(response.headers["Cache-Control"]).to include("no-store")
    response.parsed_body
  end

  def checkout_params(key:, token: nil, quantity: 1)
    params = { event_id: event.id, checkout_key: key * 64, buyer_name: "Buyer",
      buyer_email: "#{key}@example.invalid", terms_accepted: true, terms_version: PolicyRegistry.buyer_terms[:version],
      line_items: [{ ticket_type_id: ticket_type.id, quantity: quantity }] }
    params[:waiting_room_token] = token if token
    params
  end

  def submit(**)
    post "/api/v1/orders", params: checkout_params(**), as: :json
  end

  it "defaults to off and accepts ordinary public checkout without a token" do
    get admin_path, headers: auth_headers(admin)
    expect(response.parsed_body).to eq("enabled" => false, "admissions_per_second" => 3, "waiting" => 0,
      "admitted" => 0, "completed" => 0)
    expect(visit(1, join: true)).to include("status" => "disabled")
    expect(CheckoutWaitingRoom.count).to eq(0)
    submit(key: "a")
    expect(response).to have_http_status(:created)
  end

  it "issues batches in FIFO order at the live rate and keeps identity across visits" do
    freeze_time do
      configure
      room = CheckoutWaitingRoom.find_by!(event: event)
      room.update!(next_admission_at: 1.second.from_now)
      (1..5).each do |visitor|
        expect(visit(visitor, join: true)).to include("status" => "waiting", "position" => visitor)
      end
      expect(visit(2, join: true)).to include("position" => 2)

      travel 1.second
      expect(visit(5)).to include("status" => "waiting", "position" => 2)
      first_batch = (1..3).map { |visitor| visit(visitor) }
      expect(first_batch.pluck("status")).to eq(%w[admitted admitted admitted])
      expect(first_batch.pluck("admission_token").uniq.size).to eq(3)
      expect(visit(2).fetch("admission_token")).to eq(first_batch[1].fetch("admission_token"))
      expect(Time.iso8601(first_batch[0].fetch("expires_at"))).to be >= Commerce::OrderCreator::HOLD_DURATION.from_now
      expect(visit(4)).to include("status" => "waiting", "position" => 1)

      expect(configure(rate: 1)).to include("waiting" => 2, "admitted" => 3, "completed" => 0)
      travel 1.second
      expect(visit(5)).to include("status" => "waiting", "position" => 1)
      expect(visit(4)).to include("status" => "admitted")
      travel 1.second
      expect(visit(5)).to include("status" => "admitted")

      changes = AuditLog.where(event: event, action: "event.checkout_waiting_room_updated").order(:id)
      expect(changes.pluck(:after_data)).to eq([
        { "enabled" => true, "admissions_per_second" => 3 }, { "enabled" => true, "admissions_per_second" => 1 }
      ])
    end
  end

  it "requires a valid unconsumed token, preserves capacity, and replays the original keyed order" do
    configure
    submit(key: "a")
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body).to include("code" => "waiting_room_required", "checkout_recovery_required" => false)
    expect(event.orders).to be_empty

    token = visit(1, join: true).fetch("admission_token")
    submit(key: "b", token: token, quantity: 99)
    expect(response).to have_http_status(:unprocessable_content)
    expect(CheckoutWaitingRoomEntry.sole.consumed_at).to be_nil

    submit(key: "c", token: token)
    expect(response).to have_http_status(:created), response.body
    order = event.orders.sole
    expect(CheckoutWaitingRoomEntry.sole).to have_attributes(order_id: order.id, consumed_at: be_present)

    submit(key: "d", token: token)
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body).to include("code" => "waiting_room_required")
    submit(key: "c", token: token)
    expect(response).to have_http_status(:created)
    expect(response.parsed_body.fetch("id")).to eq(order.id)
    expect(event.orders.count).to eq(1)
    expect(ticket_type.reload.quantity_sold).to eq(1)

    get admin_path, headers: auth_headers(admin)
    expect(response.parsed_body).to include("waiting" => 0, "admitted" => 0, "completed" => 1)
  end

  it "expires admission and invalidates all old tokens after reopening" do
    configure
    old_token = visit(1, join: true).fetch("admission_token")
    travel CheckoutWaitingRooms::Queue::ADMISSION_TTL + 1.second do
      submit(key: "a", token: old_token)
      expect(response.parsed_body).to include("code" => "waiting_room_required")
      expect(visit(1)).to include("status" => "rejoin", "place_lost" => true)
      second_token = visit(1, join: true).fetch("admission_token")
      expect(second_token).not_to eq(old_token)

      configure(enabled: false)
      configure
      submit(key: "b", token: second_token)
      expect(response.parsed_body).to include("code" => "waiting_room_required")
      expect(event.orders).to be_empty
    end
  end

  it "refuses missing and expired admission before claiming a checkout attempt or locking an event" do
    configure
    token = visit(1, join: true).fetch("admission_token")
    travel CheckoutWaitingRooms::Queue::ADMISSION_TTL + 1.second do
      statements = []
      recorder = ->(*args) { statements << args.last[:sql] }
      ActiveSupport::Notifications.subscribed(recorder, "sql.active_record") do
        submit(key: "a")
        expect(response.parsed_body).to include("code" => "waiting_room_required")
        submit(key: "b", token: token)
        expect(response.parsed_body).to include("code" => "waiting_room_required")
      end
      expect(statements.grep(/FROM "events".*FOR (?:NO KEY )?UPDATE/i)).to be_empty
      expect(CheckoutAttempt.count).to eq(0)
    end
  end

  it "joins before scheduled sales and admits the present buyers in order after opening" do
    freeze_time do
      opens_at = 20.seconds.from_now
      ticket_type.update!(sales_start_at: opens_at)
      configure(rate: 1)
      expect(visit(1, join: true)).to include("status" => "waiting", "position" => 1,
        "sales_open_at" => opens_at.iso8601(3), "poll_after" => be_between(2, 3))
      expect(visit(2, join: true)).to include("status" => "waiting", "position" => 2)
      travel 19.seconds
      expect(visit(2)).to include("status" => "waiting")
      expect(CheckoutWaitingRoomEntry.waiting.count).to eq(2)
      travel 1.second
      expect(visit(2)).to include("status" => "waiting", "position" => 1)
      expect(visit(1)).to include("status" => "admitted")
      travel 1.second
      expect(visit(2)).to include("status" => "admitted")
    end
  end

  it "waits for enough seats for a whole family pass and issues a token when they fit" do
    freeze_time do
      night = create(:event, :published, organizer_profile: event.organizer_profile, max_capacity: 3)
      ticket_type.update!(admissions_per_night: 4)
      TicketTypeIncludedEvent.create!(ticket_type: ticket_type, included_event: night, position: 0)

      configure(rate: 1)
      expect(visit(1, join: true)).to include("status" => "waiting")
      night.update!(max_capacity: 4)
      travel 5.seconds
      admitted = visit(1)
      expect(admitted).to include("status" => "admitted")
      submit(key: "a", token: admitted.fetch("admission_token"))
      expect(response).to have_http_status(:created)
      expect(night.tickets.count).to eq(4)
    end
  end

  it "waits when the event has suspended sales even with an open ticket type" do
    configure
    event.update_columns(sales_suspended_at: Time.current)
    expect(visit(1, join: true)).to include("status" => "waiting")
    expect(CheckoutWaitingRoomEntry.sole.admitted_at).to be_nil
  end

  it "uses the room's own rank even before issuance, with gaps in the global sequence" do
    configure
    room = CheckoutWaitingRoom.sole
    room.update!(next_admission_at: 1.minute.from_now)
    expect(visit(1)).to include("status" => "rejoin", "place_lost" => false)
    expect(visit(1, join: true)).to include("position" => 1)
    other_room = CheckoutWaitingRoom.create!(event: create(:event))
    other_room.current_entries.create!(visitor_digest: "unrelated")
    expect(visit(2, join: true)).to include("position" => 2)
  end

  it "bounds rank scans on deep queues and shows position again near the front" do
    stub_const("CheckoutWaitingRooms::Queue::POSITION_SCAN_LIMIT", 2)
    configure(rate: 1)
    room = CheckoutWaitingRoom.sole
    room.update!(next_admission_at: 1.minute.from_now)
    visit(1, join: true)
    visit(2, join: true)
    expect(visit(3, join: true)).to include("position" => nil, "poll_after" => be_between(2, 3))
    room.update!(next_admission_at: nil)
    expect(visit(3)).to include("position" => 2)
  end

  it "skips the position count query for buyers past the cached frontier" do
    stub_const("CheckoutWaitingRooms::Queue::POSITION_SCAN_LIMIT", 2)
    freeze_time do
      ticket_type.update!(sales_start_at: 30.seconds.from_now)
      configure(rate: 1)
      room = CheckoutWaitingRoom.sole
      room.update!(next_admission_at: 1.minute.from_now)
      (1..4).each { |visitor| visit(visitor, join: true) }

      # Trigger issuance pass before sales open to populate position_frontier_id.
      room.update!(next_admission_at: nil)
      expect(visit(1)).to include("status" => "waiting", "position" => 1)
      entries = room.current_entries.waiting.order(:id).to_a
      expect(room.reload.position_frontier_id).to eq(entries[1].id)

      # Buyer 2 is at the frontier and still gets an exact position.
      expect(visit(2)).to include("status" => "waiting", "position" => 2)

      # Buyers past the frontier skip the position COUNT query entirely and receive a position band.
      statements = []
      recorder = ->(*args) { statements << args.last[:sql] }
      ActiveSupport::Notifications.subscribed(recorder, "sql.active_record") do
        expect(visit(3)).to include("status" => "waiting", "position" => nil,
          "position_band" => { "min" => 2, "max" => nil }, "admissions_per_second" => 1)
        expect(visit(4)).to include("status" => "waiting", "position" => nil,
          "position_band" => { "min" => 2, "max" => nil }, "admissions_per_second" => 1)
      end
      expect(statements.grep(/COUNT\(\*\) FILTER/i)).to be_empty

      # Once sales open and buyer 1 is admitted, the frontier advances so buyer 3 gets an exact position.
      travel 30.seconds
      expect(visit(3)).to include("status" => "waiting", "position" => 2, "position_band" => nil)
      expect(room.reload.position_frontier_id).to eq(entries[2].id)
    end
  end

  it "records multi-depth frontiers and reports approximate bands for deep buyers without extra queries" do
    stub_const("CheckoutWaitingRooms::Queue::POSITION_SCAN_LIMIT", 2)
    stub_const("CheckoutWaitingRooms::Queue::POSITION_FRONTIER_DEPTHS", [2, 5, 10, 20])
    freeze_time do
      ticket_type.update!(sales_start_at: 30.seconds.from_now)
      configure(rate: 3)
      room = CheckoutWaitingRoom.sole
      room.update!(next_admission_at: 1.minute.from_now)
      (1..12).each { |visitor| visit(visitor, join: true) }

      room.update!(next_admission_at: nil)
      expect(visit(1)).to include("status" => "waiting", "position" => 1, "position_band" => nil,
        "generation" => room.generation, "admissions_per_second" => 3)

      entries = room.current_entries.waiting.order(:id).to_a
      expect(room.reload.position_frontier_id).to eq(entries[1].id)
      expect(room.position_frontiers).to eq(
        "2" => entries[1].id,
        "5" => entries[4].id,
        "10" => entries[9].id
      )

      statements = []
      recorder = ->(*args) { statements << args.last[:sql] }
      ActiveSupport::Notifications.subscribed(recorder, "sql.active_record") do
        expect(visit(3)).to include("position" => nil, "position_band" => { "min" => 2, "max" => 5 },
          "generation" => room.generation, "entry_id" => entries[2].id)
        expect(visit(5)).to include("position" => nil, "position_band" => { "min" => 2, "max" => 5 })
        expect(visit(6)).to include("position" => nil, "position_band" => { "min" => 5, "max" => 10 })
        expect(visit(10)).to include("position" => nil, "position_band" => { "min" => 5, "max" => 10 })
        expect(visit(11)).to include("position" => nil, "position_band" => { "min" => 10, "max" => nil })
        expect(visit(12)).to include("position" => nil, "position_band" => { "min" => 10, "max" => nil })
      end
      expect(statements.grep(/COUNT\(\*\) FILTER/i)).to be_empty
    end
  end

  it "resets cached frontiers when toggling the waiting room off or on, but keeps them on rate-only updates" do
    stub_const("CheckoutWaitingRooms::Queue::POSITION_SCAN_LIMIT", 2)
    stub_const("CheckoutWaitingRooms::Queue::POSITION_FRONTIER_DEPTHS", [2, 5])
    freeze_time do
      ticket_type.update!(sales_start_at: 30.seconds.from_now)
      configure(rate: 2)
      room = CheckoutWaitingRoom.sole
      room.update!(next_admission_at: 1.minute.from_now)
      (1..6).each { |visitor| visit(visitor, join: true) }

      room.update!(next_admission_at: nil)
      visit(1)
      entries = room.current_entries.waiting.order(:id).to_a
      expect(room.reload.position_frontier_id).to eq(entries[1].id)
      expect(room.position_frontiers).to eq("2" => entries[1].id, "5" => entries[4].id)

      # Rate-only change leaves frontiers intact.
      configure(enabled: true, rate: 5)
      expect(room.reload.position_frontier_id).to eq(entries[1].id)
      expect(room.position_frontiers).to eq("2" => entries[1].id, "5" => entries[4].id)

      # Disabling resets frontiers.
      configure(enabled: false, rate: 5)
      expect(room.reload.position_frontier_id).to be_nil
      expect(room.position_frontiers).to eq({})

      # Re-enabling starts a new generation with empty frontiers even if stale values were written.
      initial_generation = room.generation
      room.update_columns(position_frontier_id: entries[1].id, position_frontiers: { "2" => entries[1].id })
      configure(enabled: true, rate: 3)
      expect(room.reload.generation).to eq(initial_generation + 1)
      expect(room.position_frontier_id).to be_nil
      expect(room.position_frontiers).to eq({})
      expect(visit(1, join: true)).to include("status" => "waiting", "position" => 1, "generation" => initial_generation + 1)
    end
  end

  it "retires abandoned entries past return grace at issuance so they do not block counts or issuance" do
    stub_const("CheckoutWaitingRooms::Queue::POSITION_SCAN_LIMIT", 2)
    freeze_time do
      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with("HAFAPASS_WAITING_ROOM_RETURN_GRACE_SECONDS").and_return("120")
      ticket_type.update!(sales_start_at: 130.seconds.from_now)
      configure(rate: 1)
      room = CheckoutWaitingRoom.sole
      room.update!(next_admission_at: 5.minutes.from_now)

      visit(1, join: true)
      visit(2, join: true)
      abandoned = room.current_entries.order(:id).to_a

      travel 121.seconds
      # Before issuance runs, the 2 abandoned entries fill the scan limit.
      expect(visit(3, join: true)).to include("status" => "waiting", "position" => nil)

      # Next issuance pass retires entries past return grace even before sales open.
      room.update!(next_admission_at: nil)
      expect(visit(3)).to include("status" => "waiting", "position" => 1)
      expect(abandoned.map { |entry| entry.reload.retired_at }).to all(be_present)
      expect(room.current_entries.waiting.count).to eq(1)
      expect(room.reload.position_frontier_id).to be_nil

      # Retired buyers still see place_lost: true on GET and get a new place on explicit rejoin.
      expect(visit(1)).to include("status" => "rejoin", "place_lost" => true)
      expect(visit(1, join: true)).to include("status" => "waiting", "position" => 2)

      # When sales open, active buyer 3 is admitted cleanly.
      travel 9.seconds
      expect(visit(3)).to include("status" => "admitted")
    end
  end

  it "skips an absent buyer at issuance and restores their original place after two minutes" do
    freeze_time do
      configure(rate: 1)
      room = CheckoutWaitingRoom.sole
      room.update!(next_admission_at: 110.seconds.from_now)
      visit(1, join: true)
      original = room.current_entries.sole
      travel 110.seconds
      expect(visit(2, join: true)).to include("status" => "admitted")
      expect(original.reload.admitted_at).to be_nil
      room.update!(next_admission_at: 30.seconds.from_now)
      expect(visit(3, join: true)).to include("position" => 1)

      travel 10.seconds
      expect(visit(1)).to include("status" => "waiting", "position" => 1)
      expect(original.reload.last_seen_at).to eq(Time.current)
      expect(original.retired_at).to be_nil
      expect(visit(3)).to include("position" => 2)
      expect(room.current_entries.count).to eq(3)

      travel 20.seconds
      expect(visit(3)).to include("status" => "waiting", "position" => 1)
      expect(visit(1)).to include("status" => "admitted")
    end
  end

  it "reports a lost place after the configured grace and gives an explicit rejoin a new place" do
    freeze_time do
      configure
      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with("HAFAPASS_WAITING_ROOM_RETURN_GRACE_SECONDS").and_return("120")
      room = CheckoutWaitingRoom.sole
      room.update!(next_admission_at: 30.minutes.from_now)
      visit(1, join: true)
      original = room.current_entries.sole

      travel 121.seconds
      expect(visit(2, join: true)).to include("position" => 1)
      expect(visit(1)).to include("status" => "rejoin", "place_lost" => true)
      expect(original.reload.retired_at).to be_nil
      expect(visit(1, join: true)).to include("position" => 2)
      expect(original.reload.retired_at).to be_present
    end
  end

  it "applies a shared join throttle across rotating visitor headers and leaves polls available" do
    configure
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("RACK_ATTACK_WAITING_ROOM_JOINS_PER_IP_10M").and_return("2")
    %w[a b c].each { |visitor| post public_path, headers: { "X-Waiting-Room-Id" => visitor * 64 } }
    expect(response).to have_http_status(:too_many_requests)
    expect(response.headers["Retry-After"].to_i).to be > 0
    get public_path, headers: { "X-Waiting-Room-Id" => "a" * 64 }
    expect(response).to have_http_status(:ok)
    expect(CheckoutWaitingRoomEntry.count).to eq(2)
  end

  it "caps live entries per network and frees the slot after a waiter goes stale" do
    configure
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("HAFAPASS_WAITING_ROOM_LIVE_ENTRIES_PER_IP").and_return("1")
    CheckoutWaitingRoom.sole.update!(next_admission_at: 1.hour.from_now)
    visit(1, join: true)
    post public_path, headers: { "X-Waiting-Room-Id" => "b" * 64 }
    expect(response).to have_http_status(:too_many_requests)
    expect(response.parsed_body).to include("code" => "waiting_room_network_limit")
    travel 61.seconds
    expect(visit(2, join: true)).to include("status" => "waiting")
    allow(Rails.logger).to receive(:warn).and_call_original
    expect(Rails.logger).to receive(:warn).with(/"event":"waiting_room_network_limit".*"limit":"live_entries"/)
    get public_path, headers: { "X-Waiting-Room-Id" => "0" * 63 + "1" }
    expect(response).to have_http_status(:too_many_requests)
    expect(response.parsed_body).to include("code" => "waiting_room_network_limit")
    expect(CheckoutWaitingRoomEntry.order(:id).first.retired_at).to be_nil
  end

  it "grandfathers only the original in-flight checkout during the hold window" do
    freeze_time do
      payload = checkout_params(key: "a")
      controller = Api::V1::OrdersController.new
      canonical = controller.send(:canonical_checkout_request, payload.except(:checkout_key).deep_stringify_keys.merge("authenticated_buyer_id" => nil))
      attempt = CheckoutAttempt.claim!(key_digest: Digest::SHA256.hexdigest("a" * 64),
        request_digest: Digest::SHA256.hexdigest(JSON.generate(canonical)))
      attempt.attempt.release!(attempt.lease_token)

      travel 1.second
      configure
      submit(key: "a", quantity: 2)
      expect(response.parsed_body).to include("code" => "waiting_room_required")
      submit(key: "b")
      expect(response.parsed_body).to include("code" => "waiting_room_required")
      submit(key: "a")
      expect(response).to have_http_status(:created), response.body
    end
  end

  it "does not grandfather an attempt older than the checkout hold window" do
    payload = checkout_params(key: "a").except(:checkout_key).deep_stringify_keys.merge("authenticated_buyer_id" => nil)
    canonical = Api::V1::OrdersController.new.send(:canonical_checkout_request, payload)
    attempt = CheckoutAttempt.claim!(key_digest: Digest::SHA256.hexdigest("a" * 64),
      request_digest: Digest::SHA256.hexdigest(JSON.generate(canonical)))
    attempt.attempt.update_columns(created_at: 11.minutes.ago)
    configure
    submit(key: "a")
    expect(response.parsed_body).to include("code" => "waiting_room_required")
  end

  it "lets authorized cash staff bypass admission and keeps admin settings read-only for the organizer" do
    configure
    owner = event.organizer_profile.user
    headers = auth_headers(owner)
    patch admin_path, params: { enabled: false, admissions_per_second: 3 }, headers: headers, as: :json
    expect(response).to have_http_status(:forbidden)
    get "/api/v1/organizer/events/#{event.id}", headers: headers
    expect(response.parsed_body).to include("checkout_waiting_room_enabled" => true, "checkout_waiting_room_rate" => 3)
    post "/api/v1/organizer/events/#{event.id}/box_office",
      params: { line_items: [{ ticket_type_id: ticket_type.id, quantity: 1 }], payment_method: "door_cash" },
      headers: headers.merge("Idempotency-Key" => "box-office-#{SecureRandom.uuid}"), as: :json
    expect(response).to have_http_status(:created), response.body
    expect(event.orders.sole).to be_completed
    expect(CheckoutWaitingRoomEntry.count).to eq(0)
  end

  it "rolls back a configuration change when the required audit cannot be written" do
    configure
    allow(AuditLogger).to receive(:record!).and_raise(AuditLogger::WriteError, "audit unavailable")

    expect do
      patch admin_path, params: { enabled: false, admissions_per_second: 9 }, headers: auth_headers(admin), as: :json
    end.to raise_error(AuditLogger::WriteError)
    expect(event.reload).to be_checkout_waiting_room_enabled
    expect(CheckoutWaitingRoom.find_by!(event: event).admissions_per_second).to eq(3)
  end

  it "does not charge status polls to the address's generic visitor budget" do
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("RACK_ATTACK_REQ_PER_IP_5M").and_return("1")
    expect(visit(1, join: true)).to include("status" => "disabled")
    expect(visit(2)).to include("status" => "disabled")
    get "/api/v1/config"
    expect(response).to have_http_status(:ok)
    get "/api/v1/config"
    expect(response).to have_http_status(:too_many_requests)
  end
end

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

  def submit(key:, token: nil, quantity: 1)
    params = { event_id: event.id, checkout_key: key * 64, buyer_name: "Buyer",
      buyer_email: "#{key}@example.invalid", terms_accepted: true, terms_version: PolicyRegistry.buyer_terms[:version],
      line_items: [{ ticket_type_id: ticket_type.id, quantity: quantity }] }
    params[:waiting_room_token] = token if token
    post "/api/v1/orders", params: params, as: :json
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
      expect(visit(1)).to include("status" => "rejoin")
      second_token = visit(1, join: true).fetch("admission_token")
      expect(second_token).not_to eq(old_token)

      configure(enabled: false)
      configure
      submit(key: "b", token: second_token)
      expect(response.parsed_body).to include("code" => "waiting_room_required")
      expect(event.orders).to be_empty
    end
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

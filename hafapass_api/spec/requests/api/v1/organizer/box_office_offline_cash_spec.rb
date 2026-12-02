# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Offline box office cash", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:event) { create(:event, :published, starts_at: 1.hour.ago, ends_at: 4.hours.from_now, max_capacity: 12) }
  let(:type) { create(:ticket_type, event: event, name: "Adult", price_cents: 1700, quantity_available: 12) }
  let(:seller) { create(:user) }
  let(:assignment) { create(:event_staff_assignment, event: event, user: seller, role: :box_office) }
  let(:headers) { auth_headers(seller).merge("X-Organization-Id" => event.organization_id.to_s) }
  let(:location) { "Door" }
  let(:line_items) { [{ ticket_type_id: type.id, quantity: 1 }] }
  let(:path) { "/api/v1/organizer/events/#{event.id}/box_office" }
  let(:key) { "box-office-#{SecureRandom.uuid}" }
  let(:hold) do
    type.inventory_allocations.build.tap do |allocation|
      InventoryAllocationManager.new(allocation).save!(name: "Offline Door", purpose: "box_office", sales_location: location, quantity: 12)
    end
  end

  before do
    create(:organization_membership, organization: event.organization, user: seller, role: :box_office)
    assignment
    hold
    allow(EmailService).to receive(:send_order_confirmation_async)
  end

  def issue(count = 3, device = SecureRandom.uuid)
    post "#{path}/issue_offline_pack", params: {
      device_id: device, sales_location: location, line_items: [{ ticket_type_id: type.id, quantity: count }]
    }, headers: headers, as: :json
    response.parsed_body
  end

  def sync(pack, occurred_at, request_key: key, actor_headers: headers, **extra)
    post "#{path}/sync_offline_cash", params: {
      pack_token: pack.fetch("token"), device_id: pack.fetch("device_id"), line_items: line_items, occurred_at: occurred_at.iso8601(6),
      tendered_cents: 2000, change_cents: 300, **extra
    }, headers: actor_headers.merge("Idempotency-Key" => request_key), as: :json
  end

  def timed(label)
    count = 0
    start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    callback = ->(*args) do
      payload = args.last
      count += 1 unless payload[:cached] || payload[:name] == "SCHEMA"
    end
    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { yield }
    ms = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - start) * 1000
    warn format("%s: %d SQL statements, %.1f ms", label, count, ms) if ENV["REPORT_OFFLINE_CASH_SQL"] == "1"
  end

  it "reserves, syncs once, admits at the offline time, and settles the drawer by seller/location" do
    warm_key = "box-office-#{SecureRandom.uuid}"
    timed("online cash sell-and-admit API") do
      post path, params: { line_items: line_items, payment_method: "door_cash", admit_now: true, sales_location: location },
        headers: headers.merge("Idempotency-Key" => warm_key), as: :json
    end
    expect(response).to have_http_status(:created)
    pack = issue
    expect(response).to have_http_status(:ok)
    expect(hold.reload).to have_attributes(issued_quantity: 1, offline_reserved_quantity: 3, remaining_quantity: 8)
    expect(pack.fetch("items")).to contain_exactly(include("name" => "Adult", "unit_price_cents" => 1700, "remaining" => 3))
    expect(issue(3, pack.fetch("device_id")).fetch("id")).to eq(pack.fetch("id"))
    occurred_at = Time.current.change(usec: 0) + 2.seconds

    timed("one offline cash sync API") { sync(pack, occurred_at) }
    expect(response).to have_http_status(:created)
    id = response.parsed_body.fetch("id")
    sync(pack, occurred_at)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("id")).to eq(id)
    order = Order.find(id)
    expect(order).to have_attributes(sold_by: seller, sales_location: "Door", total_cents: 1700, completed_at: occurred_at)
    expect(order.tickets.sole).to have_attributes(status: "checked_in", inventory_allocation_id: hold.id)
    expect(AdmissionAction.find_by!(ticket: order.tickets.sole)).to have_attributes(source: "offline", occurred_at: occurred_at)
    expect(hold.reload).to have_attributes(issued_quantity: 2, offline_reserved_quantity: 2, remaining_quantity: 8)
    expect(AuditLog.where(action: "box_office.offline_cash_synced", auditable: order).count).to eq(1)
    expect(EmailService).not_to have_received(:send_order_confirmation_async).with(order)

    get "#{path}/drawer_report", headers: headers
    expect(response.parsed_body).to include("offline_devices_unconfirmed" => 1, "offline_over_allotment_orders" => 0)
    expect(response.parsed_body.fetch("by_seller_and_location")).to contain_exactly(
      include("location" => "Door", "seller_id" => seller.id, "cash_cents" => 3400))
    post "#{path}/close_offline_pack", params: { pack_token: pack.fetch("token") }, headers: headers, as: :json
    expect(response).to have_http_status(:no_content)
    expect(hold.reload.offline_reserved_quantity).to eq(0)
    get "#{path}/drawer_report", headers: headers
    expect(response.parsed_body.fetch("offline_devices_unconfirmed")).to eq(0)
  end

  it "accepts an in-window sale after expiry and revocation, and rejects a later sale or another seller" do
    pack = issue
    occurred_at = Time.current
    event.organization.event_staff_assignments.where(id: assignment.id).delete_all
    travel_to(Time.iso8601(pack.fetch("expires_at")) + 1.hour) do
      issue
      expect(response).to have_http_status(:forbidden)
      sync(pack, Time.current)
      expect(response).to have_http_status(:unprocessable_entity)
      sync(pack, occurred_at, actor_headers: auth_headers(create(:user)))
      expect(response).to have_http_status(:forbidden)
      sync(pack, occurred_at)
      expect(response).to have_http_status(:created)
    end
  end

  it "uses the frozen price and original UUID to reconcile a lost online response" do
    pack = issue
    post path, params: { line_items: line_items, payment_method: "door_cash", admit_now: true, sales_location: location },
      headers: headers.merge("Idempotency-Key" => key), as: :json
    expect(response).to have_http_status(:created)
    id = response.parsed_body.fetch("id")
    type.update!(price_cents: 2500)
    sync(pack, Time.current, recover_online: true)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to include("id" => id, "offline_cash_details" => include("recovered_online" => true))
    expect(event.orders.count).to eq(1)
    expect(AdmissionAction.where(event: event).count).to eq(1)
    expect(hold.reload).to have_attributes(issued_quantity: 1, offline_reserved_quantity: 2)
  end

  it "rejects modified tokens and a second device trying to reserve the first device's stock" do
    pack = issue(12)
    issue
    expect(response).to have_http_status(:unprocessable_entity)
    sync(pack.merge("token" => "#{pack.fetch('token')}tampered"), Time.current)
    expect(response).to have_http_status(:forbidden)
    expect(event.orders).to be_empty
  end

  it "records a sold-out over-allotment and keeps the event cap exhausted" do
    InventoryAllocationManager.new(hold).save!(quantity: 2)
    type.update!(quantity_available: 4)
    event.update!(max_capacity: 4)
    pack = issue(2)
    offline_time = Time.current
    InventoryAllocationManager.new(hold).release!
    post path, params: { line_items: [{ ticket_type_id: type.id, quantity: 4 }], payment_method: "door_cash",
      sales_location: location }, headers: headers.merge("Idempotency-Key" => SecureRandom.uuid), as: :json
    expect(response).to have_http_status(:created)
    online = Order.find(response.parsed_body.fetch("id"))

    2.times do
      sync(pack, offline_time, request_key: "box-office-#{SecureRandom.uuid}")
      expect(response).to have_http_status(:created)
      expect(response.parsed_body.fetch("offline_cash_details")).to include(
        "capacity_extended_quantity" => 1, "capacity_extensions" => { type.id.to_s => 1 }, "over_allotment_quantity" => 1)
    end
    expect(type.reload).to have_attributes(quantity_sold: 6, quantity_available: 4, offline_overflow_quantity: 2)
    expect(EventCapacity.committed_for(event.reload)).to eq(6)
    expect(event.max_capacity).to eq(4)
    expect(EventCapacity.remaining_for(event)).to eq(0)
    expect(event.orders.pluck(:total_cents)).to match_array([6800, 1700, 1700])
    expect(AdmissionAction.where(event: event).count).to eq(2)

    expect(type.available_quantity).to eq(0)
    owner_headers = auth_headers(event.organizer_profile.user).merge("X-Organization-Id" => event.organization_id.to_s)
    post "#{path.delete_suffix('/box_office')}/orders/#{online.id}/refund", params: {
      ticket_ids: [online.tickets.first.id], reason: "Cash returned",
      cash_return: { reference: "door-return", returned_at: Time.current.iso8601(6) }
    }, headers: owner_headers.merge("Idempotency-Key" => SecureRandom.uuid), as: :json
    expect(response).to have_http_status(:created)
    expect(type.reload).to have_attributes(quantity_sold: 5, offline_overflow_quantity: 2, available_quantity: 0)
    expect(EventCapacity.committed_for(event.reload)).to eq(5)

    get "#{path}/drawer_report", headers: headers
    expect(response.parsed_body).to include("offline_over_allotment_orders" => 2, "offline_capacity_extended_orders" => 2)
  end

  it "counts active checkout reservations before booking unbacked offline admissions" do
    InventoryAllocationManager.new(hold).save!(quantity: 2)
    type.update!(quantity_available: 4)
    event.update!(max_capacity: 4)
    pack = issue(2)
    offline_time = Time.current
    InventoryAllocationManager.new(hold).release!
    post path, params: { line_items: [{ ticket_type_id: type.id, quantity: 2 }], payment_method: "door_cash",
      sales_location: location }, headers: headers.merge("Idempotency-Key" => SecureRandom.uuid), as: :json
    expect(response).to have_http_status(:created)
    pending = create(:order, :pending, event: event)
    item = create(:order_item, order: pending, ticket_type: type, quantity: 2)
    create(:inventory_hold, order: pending, order_item: item)

    sync(pack, offline_time, line_items: [{ ticket_type_id: type.id, quantity: 2 }], tendered_cents: 4000, change_cents: 600)
    expect(response).to have_http_status(:created)
    expect(type.reload).to have_attributes(quantity_sold: 4, quantity_available: 4, offline_overflow_quantity: 2)
    expect(type).to be_valid
    expect(type.available_quantity).to eq(0)
    expect(EventCapacity.committed_for(event)).to eq(6)
    expect(Commerce::OrderLifecycle.complete!(pending)).to eq(:completed)
    expect(type.reload).to have_attributes(quantity_sold: 6, quantity_available: 4, available_quantity: 0)
    expect(type).to be_valid
  end

  it "draws from the voided pack's restored hold without increasing the type's overflow" do
    pack = issue(3)
    offline_time = Time.current
    manager = event.organizer_profile.user
    owner_headers = auth_headers(manager).merge("X-Organization-Id" => event.organization_id.to_s)
    post "#{path}/offline_packs/#{pack.fetch('id')}/void", params: { reason: "Lost device" }, headers: owner_headers, as: :json
    expect(response).to have_http_status(:no_content)
    post "#{path}/offline_pack_status", params: { pack_token: pack.fetch("token"), device_id: pack.fetch("device_id") },
      headers: headers, as: :json
    expect(response.parsed_body.fetch("status")).to eq("voided")

    sync(pack, offline_time, line_items: [{ ticket_type_id: type.id, quantity: 2 }], tendered_cents: 4000, change_cents: 600)
    expect(response).to have_http_status(:created)
    expect(response.parsed_body.fetch("offline_cash_details")).to include("after_void" => true, "over_allotment_quantity" => 0)
    expect(hold.reload).to have_attributes(issued_quantity: 2, remaining_quantity: 10, offline_reserved_quantity: 0)
    post path, params: { line_items: [{ ticket_type_id: type.id, quantity: 10 }], payment_method: "door_cash",
      sales_location: location }, headers: headers.merge("Idempotency-Key" => SecureRandom.uuid), as: :json
    expect(response).to have_http_status(:created)
    expect(type.reload).to have_attributes(quantity_sold: 12, quantity_available: 12, offline_overflow_quantity: 0)
    expect(type).to be_valid
    expect(EventCapacity.remaining_for(event)).to eq(0)
  end

  it "lets a manager void a lost pack and later records an unsynced cancelled-event sale" do
    pack = issue(3)
    offline_time = Time.current
    sync(pack, offline_time)
    expect(response).to have_http_status(:created)
    original_id = response.parsed_body.fetch("id")
    owner_headers = auth_headers(event.organizer_profile.user).merge("X-Organization-Id" => event.organization_id.to_s)
    void_path = "#{path}/offline_packs/#{pack.fetch('id')}/void"
    post void_path, params: { reason: "Lost phone" }, headers: headers, as: :json
    expect(response).to have_http_status(:forbidden)
    get "#{path}/drawer_report", headers: owner_headers
    expect(response.parsed_body.fetch("offline_open_packs")).to contain_exactly(include("id" => pack.fetch("id")))
    post void_path, params: { reason: " " }, headers: owner_headers, as: :json
    expect(response).to have_http_status(:unprocessable_entity)
    post void_path, params: { reason: "Lost phone" }, headers: owner_headers, as: :json
    expect(response).to have_http_status(:no_content)
    expect(hold.reload).to have_attributes(offline_reserved_quantity: 0, issued_quantity: 1)
    expect(AuditLog.find_by!(action: "box_office.offline_pack_voided").metadata).to include("void_reason" => "Lost phone")
    get "#{path}/drawer_report", headers: owner_headers
    expect(response.parsed_body).to include("offline_devices_unconfirmed" => 0, "offline_open_packs" => [])

    event.update_columns(status: Event.statuses.fetch("cancelled"))
    late_key = "box-office-#{SecureRandom.uuid}"
    sync(pack, offline_time, request_key: late_key)
    expect(response).to have_http_status(:created)
    order = Order.find(response.parsed_body.fetch("id"))
    expect(order.offline_cash_details).to include("after_void" => true, "after_cancellation" => true, "over_allotment_quantity" => 0)
    expect(order.processing_fee_bearer_snapshot).to eq("organizer")
    expect(order.tickets.sole).to be_checked_in
    expect(Order.find(original_id)).to be_completed
    sync(pack, offline_time, request_key: late_key)
    expect(response).to have_http_status(:ok)
    expect(event.orders.count).to eq(2)
    get "#{path}/drawer_report", headers: owner_headers
    expect(response.parsed_body).to include("offline_after_void_orders" => 1, "offline_after_cancellation_orders" => 1)
  end

  it "refuses a pack presented by a different device without consuming the allotment" do
    pack = issue(2)
    offline_time = Time.current
    sync(pack, offline_time, device_id: SecureRandom.uuid)
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body.fetch("code")).to eq("offline_cash_wrong_device")
    expect(hold.reload.offline_reserved_quantity).to eq(2)
    sync(pack, offline_time)
    expect(response).to have_http_status(:created)
  end
end

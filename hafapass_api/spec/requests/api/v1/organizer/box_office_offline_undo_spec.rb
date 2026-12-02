# frozen_string_literal: true

require "rails_helper"

# "Undo last sale" (PR #284) meets offline cash (PR #283).
RSpec.describe "Box office undo and offline cash", type: :request do
  let(:event) { create(:event, :published, starts_at: 1.hour.ago, ends_at: 4.hours.from_now, max_capacity: 12) }
  let(:type) { create(:ticket_type, event: event, name: "Adult", price_cents: 1700, quantity_available: 12) }
  let(:seller) { create(:user, first_name: "Ana", last_name: "Cruz") }
  let(:headers) { auth_headers(seller).merge("X-Organization-Id" => event.organization_id.to_s) }
  let(:location) { "Door" }
  let(:line_items) { [{ ticket_type_id: type.id, quantity: 1 }] }
  let(:path) { "/api/v1/organizer/events/#{event.id}/box_office" }
  let(:undo_path) { "/api/v1/organizer/events/#{event.id}/box_office_undo" }
  let(:key) { "box-office-#{SecureRandom.uuid}" }
  let(:hold) do
    type.inventory_allocations.build.tap do |allocation|
      InventoryAllocationManager.new(allocation).save!(name: "Offline Door", purpose: "box_office", sales_location: location, quantity: 12)
    end
  end

  before do
    create(:organization_membership, organization: event.organization, user: seller, role: :box_office)
    create(:event_staff_assignment, event: event, user: seller, role: :box_office)
    hold
    allow(EmailService).to receive(:send_order_confirmation_async)
    allow(EmailService).to receive(:send_refund_notification_async)
  end

  def issue(count = 3, device = SecureRandom.uuid)
    post "#{path}/issue_offline_pack", params: {
      device_id: device, sales_location: location, line_items: [{ ticket_type_id: type.id, quantity: count }]
    }, headers: headers, as: :json
    expect(response).to have_http_status(:created).or have_http_status(:ok)
    response.parsed_body
  end

  def sell_online(request_key = key)
    post path, params: { line_items: line_items, payment_method: "door_cash", admit_now: true, sales_location: location },
      headers: headers.merge("Idempotency-Key" => request_key), as: :json
    expect(response).to have_http_status(:created)
    Order.find(response.parsed_body.fetch("id"))
  end

  it "puts an offline upload of a sale undone in the meantime on the attention list without using the pack" do
    pack = issue
    reserved_before = hold.reload.offline_reserved_quantity
    order = sell_online
    post undo_path, params: { order_id: order.id }, headers: headers
    expect(response).to have_http_status(:created), response.body

    # The device's offline copy of the same sale arrives after the undo.
    post "#{path}/sync_offline_cash", params: {
      pack_token: pack.fetch("token"), device_id: pack.fetch("device_id"), line_items: line_items,
      occurred_at: Time.current.iso8601(6), tendered_cents: 2000, change_cents: 300, recover_online: true
    }, headers: headers.merge("Idempotency-Key" => key), as: :json

    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body).to include("code" => "offline_cash_needs_attention", "reason" => "sale_undone",
      "error" => a_string_matching(/#{order.reference} was undone after it was taken/))
    expect(order.reload).to have_attributes(status: "refunded", offline_cash_details: nil)
    expect(hold.reload.offline_reserved_quantity).to eq(reserved_before)
    expect(OfflineCashPack.find(pack.fetch("id")).lines.sum { |line| line.fetch("remaining") }).to eq(3)
    expect(AuditLog.where(action: "box_office.offline_cash_synced")).to be_empty
  end

  it "sends a partly refunded sale to manual review without releasing tickets" do
    pack = issue
    post path, params: { line_items: [{ ticket_type_id: type.id, quantity: 2 }], payment_method: "door_cash", admit_now: true,
      sales_location: location }, headers: headers.merge("Idempotency-Key" => key), as: :json
    expect(response).to have_http_status(:created)
    order = Order.find(response.parsed_body.fetch("id"))
    owner = event.organization.organizer_profile.user
    Commerce::RefundCreator.call(order: order, amount_cents: 1700, reason: "One ticket returned", requested_by: owner,
      idempotency_key: "partial-17", organizer_initiated: true,
      cash_return: { reference: "Door drawer", returned_at: Time.current.utc.iso8601(6) })

    post "#{path}/sync_offline_cash", params: {
      pack_token: pack.fetch("token"), device_id: pack.fetch("device_id"), line_items: [{ ticket_type_id: type.id, quantity: 2 }],
      occurred_at: Time.current.iso8601(6), tendered_cents: 3400, change_cents: 0, recover_online: true
    }, headers: headers.merge("Idempotency-Key" => key), as: :json

    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body).to include("code" => "offline_cash_needs_attention",
      "error" => a_string_matching(/manager needs to review/))
    expect(response.parsed_body).not_to have_key("reason")
    expect(order.reload.offline_cash_details).to be_nil
  end

  it "refuses to undo a sale recorded offline" do
    pack = issue
    post "#{path}/sync_offline_cash", params: {
      pack_token: pack.fetch("token"), device_id: pack.fetch("device_id"), line_items: line_items,
      occurred_at: Time.current.iso8601(6), tendered_cents: 2000, change_cents: 300
    }, headers: headers.merge("Idempotency-Key" => key), as: :json
    expect(response).to have_http_status(:created)
    order = Order.find(response.parsed_body.fetch("id"))

    post undo_path, params: { order_id: order.id }, headers: headers
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body.fetch("error")).to match(/recorded offline/)
  end

  it "refuses to undo a sale once the seller ended their shift at that location" do
    pack = issue
    order = sell_online
    post "#{path}/close_offline_pack", params: { pack_token: pack.fetch("token") }, headers: headers, as: :json
    expect(response).to have_http_status(:no_content)

    post undo_path, params: { order_id: order.id }, headers: headers
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body.fetch("error")).to match(/ended your shift at this location/)
    expect(order.reload).to be_completed
  end
end

# frozen_string_literal: true

require "rails_helper"
require "csv"

RSpec.describe "Organizer inventory holds", type: :request do
  let(:user) { create(:user, :organizer) }
  let(:profile) { create(:organizer_profile, user: user) }
  let(:event) { create(:event, :published, organizer_profile: profile, max_capacity: 4) }
  let(:type) { create(:ticket_type, :free, event: event, quantity_available: 4) }
  let(:base) { "/api/v1/organizer/events/#{event.id}" }
  let(:holds_url) { "#{base}/inventory_allocations" }
  let(:attributes) { { ticket_type_id: type.id, name: "Sponsor seats", purpose: "sponsor", quantity: 3 } }
  let(:headers) { auth_headers(user) }

  def create_hold
    post holds_url, params: attributes, headers: headers
    expect(response).to have_http_status(:created)
    response.parsed_body.fetch("id")
  end

  it "keeps held inventory out of public sales, issues a comp once, and returns released inventory to buyers" do
    id = create_hold
    get "/api/v1/events/#{event.slug}"
    expect(response.parsed_body.fetch("ticket_types").sole.fetch("quantity_remaining")).to eq(1)

    online = ->(email) do
      Commerce::OrderCreator.call(event: event, line_items: [{ ticket_type_id: type.id, quantity: 1 }],
        buyer_name: "Online Buyer", buyer_email: email, enforce_buyer_limits: true)
    end
    expect(online.call("first@example.invalid").order).to be_completed
    expect { online.call("second@example.invalid") }.to raise_error(Commerce::OrderCreator::CheckoutError, /Only 0 tickets/)
    get "/api/v1/events/#{event.slug}"
    expect(response.parsed_body.fetch("ticket_types").sole.fetch("quantity_remaining")).to eq(0)

    comp_headers = headers.merge("Idempotency-Key" => "sponsor-comp-1")
    comp_params = { guest_name: "Sample Guest", guest_email: "guest@example.invalid" }
    expect do
      2.times do
        post "#{holds_url}/#{id}/issue_comp", params: comp_params, headers: comp_headers
        expect(response).to have_http_status(:created)
      end
    end.to change(Order, :count).by(1)
    order = Order.find(response.parsed_body.fetch("order_id"))
    expect(order).to have_attributes(source: "guest_list", total_cents: 0)
    expect(order.tickets.sole).to have_attributes(attendee_name: "Sample Guest", attendee_email: "guest@example.invalid")

    post "#{holds_url}/#{id}/release", params: { quantity: 1 }, headers: headers
    expect(response).to have_http_status(:ok)
    expect(online.call("second@example.invalid").order).to be_completed
    get "#{base}/stats", headers: headers
    expect(response.parsed_body.fetch("inventory_allocations").sole).to include("quantity" => 3,
      "issued_quantity" => 1, "released_quantity" => 1, "remaining_quantity" => 1)
    post "#{base}/sales_exports", params: { columns: %w[ticket_type hold_name hold_quantity hold_issued hold_released hold_remaining] },
      headers: headers
    row = CSV.parse(response.body.delete_prefix("\uFEFF"), headers: true).find { |record| record["Hold name"] == "Sponsor seats" }
    expect(row.fields).to eq(["Free Entry", "Sponsor seats", "3", "1", "1", "1"])
    get "#{base}/reports/export.csv", params: { report_type: "sales_by_tier" }, headers: headers
    report_row = CSV.parse(response.body.delete_prefix("\uFEFF"), headers: true).find { |record| record["Hold name"] == "Sponsor seats" }
    expect(report_row.fields.last(5)).to eq(["Sponsor seats", "3", "1", "1", "1"])
    expect(AuditLog.where(action: %w[inventory_allocation.created inventory_allocation.issued inventory_allocation.released]).count).to eq(3)
  end

  it "preserves assigned guests when releasing unassigned inventory and converts their reservation at redemption" do
    id = create_hold
    post "#{base}/guest_list", params: { inventory_allocation_id: id, ticket_type_id: type.id, quantity: 2,
      guest_name: "Sample Guests", guest_email: "guests@example.invalid" }, headers: headers
    expect(response).to have_http_status(:created)
    entry_id = response.parsed_body.fetch("id")
    patch "#{holds_url}/#{id}", params: { quantity: 1 }, headers: headers
    expect(response).to have_http_status(:unprocessable_entity)

    post "#{holds_url}/#{id}/release", headers: headers
    expect(response.parsed_body).to include("released_quantity" => 1, "guest_quantity" => 2, "remaining_quantity" => 0)
    expect(type.available_quantity).to eq(2)

    post "#{base}/guest_list/#{entry_id}/redeem", headers: headers
    expect(response).to have_http_status(:ok)
    expect(InventoryAllocation.find(id)).to have_attributes(issued_quantity: 2, released_quantity: 1, remaining_quantity: 0)
    expect(type.reload.available_quantity).to eq(2)
  end

  it "lets assigned event managers manage holds and restricts box office to location inventory" do
    manager = create(:user)
    staff = create(:user)
    create(:organization_membership, organization: event.organization, user: manager, role: :box_office)
    create(:event_staff_assignment, event: event, user: manager, role: :manager)
    create(:organization_membership, organization: event.organization, user: staff, role: :box_office)
    create(:event_staff_assignment, event: event, user: staff, role: :box_office)

    post holds_url, params: attributes.merge(purpose: "box_office", sales_location: "Door"), headers: auth_headers(manager)
    expect(response).to have_http_status(:created)
    id = response.parsed_body.fetch("id")
    post "#{holds_url}/#{id}/release", headers: auth_headers(staff)
    expect(response).to have_http_status(:forbidden)
    get base, headers: auth_headers(staff)
    expect(response.parsed_body).not_to have_key("inventory_allocations")
    expect(response.parsed_body.fetch("box_office_held_inventory").fetch(type.id.to_s))
      .to eq([{ "sales_location" => "Door", "remaining_quantity" => 3 }])
  end
end

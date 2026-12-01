# frozen_string_literal: true

require "rails_helper"

# Door pricing a door-heavy event relies on (Copa de Marianas): a $0 under-5
# ticket, door-only prices on hidden ticket types, and a 2-day pass sold at
# the door on day 1.
RSpec.describe "Door pricing at the box office", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:profile) { create(:organizer_profile, :verified) }
  let(:organization) { profile.organization }
  let(:day_one) do
    create(:event, :published, organizer_profile: profile, organization: organization,
      title: "Copa Day 1", starts_at: 1.hour.ago, ends_at: 6.hours.from_now, box_office_locations: ["Door"])
  end
  let!(:adult) { create(:ticket_type, event: day_one, name: "Adult", price_cents: 1000, quantity_available: 100) }
  let!(:under_five) { create(:ticket_type, event: day_one, name: "Under 5", price_cents: 0, quantity_available: 100) }
  let!(:door_adult) do
    create(:ticket_type, event: day_one, name: "Adult (door)", price_cents: 1200, quantity_available: 100, visibility: "hidden")
  end
  let(:seller) { create(:user, first_name: "Ana", last_name: "Cruz") }
  let(:scanner_user) { create(:user, first_name: "Sam", last_name: "Reyes") }
  let(:sale_path) { "/api/v1/organizer/events/#{day_one.id}/box_office" }

  def org_headers(user)
    auth_headers(user).merge("X-Organization-Id" => organization.id.to_s)
  end

  def sell(items, admit_now: true, event: day_one)
    post "/api/v1/organizer/events/#{event.id}/box_office",
      params: { line_items: items, payment_method: "door_cash", admit_now: admit_now, sales_location: "Door" },
      headers: org_headers(seller).merge("Idempotency-Key" => SecureRandom.hex(8))
  end

  def assign(user, event, role)
    create(:event_staff_assignment, event: event, user: user, role: role)
  end

  before do
    allow(EmailService).to receive(:send_order_confirmation_async)
    create(:organization_membership, organization: organization, user: seller, role: :box_office)
    assign(seller, day_one, :box_office)
    create(:organization_membership, organization: organization, user: scanner_user, role: :scanner)
    assign(scanner_user, day_one, :scanner)
  end

  it "sells and admits a $0 under-5 ticket with no payment step" do
    sell([{ ticket_type_id: under_five.id, quantity: 2 }])
    expect(response).to have_http_status(:created), response.body
    order = Order.find(response.parsed_body.fetch("id"))
    expect(order).to have_attributes(status: "completed", total_cents: 0, payment_method: "door_cash")
    expect(order.payments).to be_empty
    expect(order.tickets).to all(be_checked_in)
    expect(Commerce::DrawerReport.call(event: day_one)[:totals]).to include(tickets_count: 2, cash_cents: 0)

    sell([{ ticket_type_id: adult.id, quantity: 1 }, { ticket_type_id: under_five.id, quantity: 1 }])
    expect(response).to have_http_status(:created), response.body
    mixed = Order.find(response.parsed_body.fetch("id"))
    expect(mixed.total_cents).to eq(1000)
    expect(mixed.tickets).to all(be_checked_in)
  end

  it "sells a hidden door-only price at the box office but not online without its access code" do
    sell([{ ticket_type_id: door_adult.id, quantity: 1 }])
    expect(response).to have_http_status(:created), response.body
    expect(response.parsed_body).to include("total_cents" => 1200, "admitted" => true)

    online = lambda do |code = nil|
      post "/api/v1/orders", params: {
        event_id: day_one.id, buyer_email: "buyer@example.com", buyer_name: "Buyer", terms_accepted: true,
        terms_version: PolicyRegistry.buyer_terms[:version], promo_code: code,
        line_items: [{ ticket_type_id: door_adult.id, quantity: 1 }]
      }.compact.to_json, headers: { "Content-Type" => "application/json", "REMOTE_ADDR" => "203.0.113.#{rand(2..250)}" }
    end
    online.call
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body["error"]).to eq("Ticket type #{door_adult.id} not found for this event")

    get "/api/v1/events/#{day_one.slug}"
    expect(response.parsed_body.fetch("ticket_types").map { |type| type["name"] }).not_to include("Adult (door)")

    code = PromoCode.new(event: day_one, code: "DOOR", kind: "access", discount_type: "fixed", discount_value: 0)
    code.promo_code_ticket_types.build(ticket_type: door_adult)
    code.save!
    online.call("DOOR")
    expect(response).to have_http_status(:created), response.body
  end

  it "admits a 2-day pass sold at the door on day 1 for day 1 only, and scans it again on day 2" do
    day_two = create(:event, :published, organizer_profile: profile, organization: organization,
      title: "Copa Day 2", starts_at: 1.day.from_now, ends_at: 1.day.from_now + 7.hours)
    assign(scanner_user, day_two, :scanner)
    # A pass is sold from its own event, which includes both days.
    weekend = create(:event, :published, organizer_profile: profile, organization: organization,
      title: "Copa weekend pass", starts_at: day_one.starts_at, ends_at: day_two.ends_at, box_office_locations: ["Door"])
    assign(seller, weekend, :box_office)
    pass = create(:ticket_type, event: weekend, name: "2-day pass", price_cents: 1800, quantity_available: 50, is_pass: true)
    pass.ticket_type_included_events.create!(included_event: day_one, position: 0)
    pass.ticket_type_included_events.create!(included_event: day_two, position: 1)

    # Sell and admit refuses passes, so the door sells the pass, then scans tonight's admission.
    sell([{ ticket_type_id: pass.id, quantity: 1 }], admit_now: true, event: weekend)
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body.fetch("error")).to match(/multi-night pass/i)
    sell([{ ticket_type_id: pass.id, quantity: 1 }], admit_now: false, event: weekend)
    expect(response).to have_http_status(:created), response.body
    order = Order.find(response.parsed_body.fetch("id"))
    children = order.tickets.where.not(parent_ticket_id: nil).index_by(&:event_id)
    expect(children.keys).to contain_exactly(day_one.id, day_two.id)

    scan = lambda do |event, ticket, sequence: 1|
      device = Admissions::DeviceRegistrar.call(event: event, user: scanner_user, identifier: "gate-#{event.id}-#{sequence}",
        name: "Gate")
      manifest = Admissions::ManifestBuilder.call(event: event, actor: scanner_user)
      Admissions::Reconciler.call(device: device, actor: scanner_user, actions: [{
        action_uuid: SecureRandom.uuid, sequence: 1, kind: "admit", source: "online", ticket_id: ticket.id,
        credential_hash: Digest::SHA256.hexdigest(ticket.reload.scan_credential), manifest_version: manifest.version,
        occurred_at: Time.current.iso8601
      }]).sole.action
    end

    expect(scan.call(day_one, children.fetch(day_one.id))).to be_result_accepted
    expect(children.fetch(day_one.id).reload).to be_checked_in
    expect(children.fetch(day_two.id).reload).to be_issued
    # Day 2's admission is not on day 1's door list.
    expect(scan.call(day_one, children.fetch(day_two.id), sequence: 2)).not_to be_result_accepted
    expect(children.fetch(day_two.id).reload).to be_issued

    travel_to(day_two.starts_at + 15.minutes) do
      expect(scan.call(day_two, children.fetch(day_two.id), sequence: 3)).to be_result_accepted
    end
    expect(children.fetch(day_two.id).reload).to be_checked_in
  end
end

# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Box office receipts", type: :request do
  let(:profile) { create(:organizer_profile) }
  let(:organization) { profile.organization }
  let(:event) { create(:event, :published, organizer_profile: profile, starts_at: 3.days.from_now) }
  let(:staff) { create(:user) }
  let(:assignment) { create(:event_staff_assignment, event: event, user: staff, role: :box_office) }
  let(:headers) { auth_headers(staff).merge("X-Organization-Id" => organization.id.to_s) }
  let(:sale_path) { "/api/v1/organizer/events/#{event.id}/box_office" }
  let(:ticket_type) { create(:ticket_type, event: event, quantity_available: 50, max_per_order: nil) }

  before do
    create(:organization_membership, organization: organization, user: staff, role: :box_office)
    assignment
  end

  def record_sale(ticket_type:, quantity: 1, **buyer)
    post sale_path, params: { line_items: [{ ticket_type_id: ticket_type.id, quantity: quantity }],
                             payment_method: "door_cash", **buyer }, headers: headers
    expect(response).to have_http_status(:created)
    Order.find(response.parsed_body.fetch("id"))
  end

  it "reloads 20 admissions with original scan credentials and handles missing buyer details" do
    order = record_sale(ticket_type: ticket_type, quantity: 20)
    initial_receipt = response.parsed_body.fetch("receipt")
    get "#{sale_path}/orders/#{order.id}", headers: headers
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to eq(initial_receipt)
    expect(response.headers["Cache-Control"]).to include("no-store")
    expect(response.parsed_body).to include("reference" => order.reference, "event_title" => event.title, "email" => nil)
    admissions = response.parsed_body.fetch("admissions")
    expect(admissions.size).to eq(20)
    expect(admissions.pluck("scan_credential")).to eq(order.tickets.order(:id).map(&:scan_credential))
    expect(admissions).to all(include("attendee_name" => nil, "tier" => ticket_type.name,
      "event" => a_hash_including("venue_name" => event.venue_name, "timezone" => event.timezone)))
  end

  it "prints one child per night and keeps the pass title, venue, tier and attendee text" do
    ticket_type.update!(is_pass: true)
    nights = Array.new(3) do |index|
      create(:event, :published, organizer_profile: profile, title: "Fictional Night #{index + 1}",
        starts_at: (index + 4).days.from_now)
    end
    nights.each { |night| ticket_type.ticket_type_included_events.create!(included_event: night) }
    name = "練習用選手🌺#{"W" * 100}"
    order = record_sale(ticket_type: ticket_type, buyer_name: name)
    get "#{sale_path}/orders/#{order.id}", headers: headers
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("event_title")).to eq(event.title)
    admissions = response.parsed_body.fetch("admissions")
    expect(admissions.size).to eq(3)
    expect(admissions).to all(include("attendee_name" => name, "tier" => ticket_type.name, "pass_night" => true))
    expect(admissions.map { |admission| admission.dig("event", "title") }).to match_array(nights.map(&:title))
    expect(admissions.pluck("scan_credential")).to match_array(order.tickets.where.not(parent_ticket_id: nil).map(&:scan_credential))
  end

  it "rejects an order outside the event and revokes reload and email access with the assignment" do
    order = record_sale(ticket_type: ticket_type)
    another_event = create(:event, :published, organizer_profile: profile)
    foreign_order = create(:order, :completed, event: another_event, source: "box_office", sold_by: staff)
    get "#{sale_path}/orders/#{foreign_order.id}", headers: headers
    expect(response).to have_http_status(:not_found)
    assignment.destroy!
    get "#{sale_path}/orders/#{order.id}", headers: headers
    expect(response).to have_http_status(:forbidden)
    post "#{sale_path}/orders/#{order.id}/email", params: { email: "buyer@example.test" }, headers: headers
    expect(response).to have_http_status(:forbidden)
  end

  it "enforces least-privilege amounts and walk-in email restrictions across box-office staff while keeping reprint and resend working" do
    other_seller = create(:user, first_name: "Maya", last_name: "Cruz")
    create(:organization_membership, organization: organization, user: other_seller, role: :box_office)
    create(:event_staff_assignment, event: event, user: other_seller, role: :box_office)
    other_headers = auth_headers(other_seller).merge("X-Organization-Id" => organization.id.to_s)

    finance_seller = create(:user, first_name: "Faye", last_name: "Lim")
    create(:organization_membership, organization: organization, user: finance_seller, role: :finance)
    create(:event_staff_assignment, event: event, user: finance_seller, role: :box_office)
    finance_headers = auth_headers(finance_seller).merge("X-Organization-Id" => organization.id.to_s)

    event_manager = create(:user, first_name: "Mina", last_name: "Santos")
    create(:organization_membership, organization: organization, user: event_manager, role: :box_office)
    create(:event_staff_assignment, event: event, user: event_manager, role: :manager)
    event_manager_headers = auth_headers(event_manager).merge("X-Organization-Id" => organization.id.to_s)

    door_order = record_sale(ticket_type: ticket_type)
    online_order = create(:order, :completed, event: event, sold_by: staff, source: "web")

    # Another ordinary seller can reopen for reprint/QR, but total_cents is hidden and walk-in email cannot be set
    get "#{sale_path}/orders/#{door_order.id}", headers: other_headers
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to include("id" => door_order.id, "reference" => door_order.reference, "email_available" => false)
    expect(response.parsed_body).not_to have_key("total_cents")
    expect(response.parsed_body.fetch("admissions").size).to eq(1)

    original_placeholder = door_order.buyer_email
    post "#{sale_path}/orders/#{door_order.id}/email", params: { email: "hijack@example.test" }, headers: other_headers
    expect(response).to have_http_status(:forbidden)
    expect(door_order.reload.buyer_email).to eq(original_placeholder)
    expect(door_order.tickets.sole.holder_email).to eq(original_placeholder)

    # Finance + box_office sees total_cents on other sellers' receipts, but without :manage_staff cannot set walk-in email
    get "#{sale_path}/orders/#{door_order.id}", headers: finance_headers
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to include("total_cents" => door_order.total_cents, "email_available" => false)

    post "#{sale_path}/orders/#{door_order.id}/email", params: { email: "finance-set@example.test" }, headers: finance_headers
    expect(response).to have_http_status(:forbidden)
    expect(door_order.reload.buyer_email).to eq(original_placeholder)

    # Event manager (and owner) sees total_cents AND can set the walk-in buyer/holder email
    get "#{sale_path}/orders/#{door_order.id}", headers: event_manager_headers
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to include("total_cents" => door_order.total_cents, "email_available" => true)

    post "#{sale_path}/orders/#{door_order.id}/email", params: { email: "handoff@example.test" }, headers: event_manager_headers
    expect(response).to have_http_status(:accepted)
    expect(door_order.reload.buyer_email).to eq("handoff@example.test")
    expect(door_order.tickets.sole.holder_email).to eq("handoff@example.test")

    # Once an order already has a deliverable buyer email, another ordinary seller CAN reopen and resend to it
    get "#{sale_path}/orders/#{door_order.id}", headers: other_headers
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to include("email" => "handoff@example.test", "email_available" => true)
    expect(response.parsed_body).not_to have_key("total_cents")

    post "#{sale_path}/orders/#{door_order.id}/email", params: { email: "handoff@example.test" }, headers: other_headers
    expect(response).to have_http_status(:accepted)

    # Owner can also reopen with full amount
    owner_headers = auth_headers(profile.user).merge("X-Organization-Id" => organization.id.to_s)
    get "#{sale_path}/orders/#{door_order.id}", headers: owner_headers
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to include("total_cents" => door_order.total_cents)

    # Non-box-office order stays hidden
    get "#{sale_path}/orders/#{online_order.id}", headers: headers
    expect(response).to have_http_status(:not_found)

    # Scanner without box_office permission stays forbidden
    scanner = create(:user)
    create(:organization_membership, organization: organization, user: scanner, role: :scanner)
    create(:event_staff_assignment, event: event, user: scanner, role: :scanner)
    get "#{sale_path}/orders/#{door_order.id}", headers: auth_headers(scanner).merge("X-Organization-Id" => organization.id.to_s)
    expect(response).to have_http_status(:forbidden)
  end

  it "lists recent door orders newest first with seller, location, and least-privilege amounts" do
    event.update!(doors_open_at: 2.hours.ago, starts_at: 1.hour.ago, ends_at: 4.hours.from_now,
      box_office_locations: [{ "name" => "Door", "admits_at_door" => true }, { "name" => "Deal Depot", "admits_at_door" => false }])
    other_seller = create(:user, first_name: "Maya", last_name: "Cruz")
    create(:organization_membership, organization: organization, user: other_seller, role: :box_office)
    create(:event_staff_assignment, event: event, user: other_seller, role: :box_office)

    first = record_sale(ticket_type: ticket_type, sales_location: "Deal Depot")
    post sale_path, params: {
      line_items: [{ ticket_type_id: ticket_type.id, quantity: 2 }],
      payment_method: "door_cash",
      sales_location: "Door",
      admit_now: true
    }, headers: auth_headers(other_seller).merge("X-Organization-Id" => organization.id.to_s)
    expect(response).to have_http_status(:created)
    second_id = response.parsed_body.fetch("id")

    create(:order, :completed, event: event, source: "web")

    # Ordinary box_office seller sees own amount, but NOT another seller's amount
    get "#{sale_path}/orders", headers: headers
    expect(response).to have_http_status(:ok)
    orders = response.parsed_body.fetch("orders")
    expect(orders.map { |row| row.fetch("id") }).to eq([second_id, first.id])
    expect(orders.first).to include(
      "seller_name" => "Maya Cruz",
      "sales_location" => "Door",
      "status" => "completed",
      "admitted" => true,
      "admitted_count" => 2,
      "ticket_count" => 2
    )
    expect(orders.first).not_to have_key("total_cents")
    expect(orders.second).to include(
      "sales_location" => "Deal Depot",
      "status" => "completed",
      "total_cents" => first.total_cents,
      "admitted" => false,
      "admitted_count" => 0
    )

    # Owner, manager, event manager, and finance+box_office see all sellers' amounts
    manager = create(:user)
    create(:organization_membership, organization: organization, user: manager, role: :manager)
    event_manager = create(:user)
    create(:organization_membership, organization: organization, user: event_manager, role: :box_office)
    create(:event_staff_assignment, event: event, user: event_manager, role: :manager)
    finance_seller = create(:user)
    create(:organization_membership, organization: organization, user: finance_seller, role: :finance)
    create(:event_staff_assignment, event: event, user: finance_seller, role: :box_office)
    [profile.user, manager, event_manager, finance_seller].each do |privileged|
      get "#{sale_path}/orders", headers: auth_headers(privileged).merge("X-Organization-Id" => organization.id.to_s)
      expect(response).to have_http_status(:ok)
      privileged_orders = response.parsed_body.fetch("orders")
      expect(privileged_orders.first["total_cents"]).to eq(ticket_type.price_cents * 2)
      expect(privileged_orders.second["total_cents"]).to eq(first.total_cents)
    end
  end

  it "never includes cancelled or transferred admission credentials" do
    order = record_sale(ticket_type: ticket_type, quantity: 3)
    cancelled, transferred, active = order.tickets.order(:id)
    cancelled.update!(status: :cancelled)
    transferred.update!(holder_user: create(:user))
    get "#{sale_path}/orders/#{order.id}", headers: headers
    expect(response.parsed_body.fetch("admissions").pluck("id")).to eq([active.id])
  end

  it "adds a walk-in email, preserves recovery ownership, and queues fulfillment only once on retry" do
    order = record_sale(ticket_type: ticket_type)
    params = { email: "Player@example.test" }
    expect(Resend::Emails).not_to receive(:send)
    expect do
      post "#{sale_path}/orders/#{order.id}/email", params: params, headers: headers
    end.to change { order.message_deliveries.where(template: "fulfillment_resend").count }.by(1)
    expect(response).to have_http_status(:accepted)
    expect(response.parsed_body).to eq("email" => "player@example.test", "email_status" => "queued")
    expect(order.reload.buyer_email).to eq("player@example.test")
    expect(order.tickets.sole.holder_email).to eq("player@example.test")

    expect do
      post "#{sale_path}/orders/#{order.id}/email", params: params, headers: headers
    end.not_to change { order.message_deliveries.count }
    expect(response).to have_http_status(:accepted)
    post "#{sale_path}/orders/#{order.id}/email", params: { email: "other@example.test" }, headers: headers
    expect(response).to have_http_status(:unprocessable_entity)
    expect(order.reload.buyer_email).to eq("player@example.test")
  end

  it "confirms an already queued purchase email without sending a duplicate" do
    order = record_sale(ticket_type: ticket_type, buyer_email: "player@example.test")
    expect do
      post "#{sale_path}/orders/#{order.id}/email", params: { email: order.buyer_email }, headers: headers
    end.not_to change { order.message_deliveries.count }
    expect(response).to have_http_status(:accepted)
    expect(response.parsed_body.fetch("email_status")).to eq("queued")
  end

  it "reloads a 20-ticket receipt with the same few queries as a single ticket" do
    reload_query_count = lambda do |order|
      count = 0
      counter = lambda do |*, payload|
        count += 1 unless payload[:name] == "SCHEMA" || payload[:sql].match?(/\A\s*(BEGIN|COMMIT|SAVEPOINT|RELEASE)/i)
      end
      ActiveSupport::Notifications.subscribed(counter, "sql.active_record") do
        get "#{sale_path}/orders/#{order.id}", headers: headers
      end
      expect(response).to have_http_status(:ok)
      count
    end
    single = reload_query_count.call(record_sale(ticket_type: ticket_type))
    twenty_order = record_sale(ticket_type: ticket_type, quantity: 20)
    twenty = reload_query_count.call(twenty_order)
    expect(response.parsed_body.fetch("admissions").size).to eq(20)
    expect(twenty).to eq(single)
    expect(twenty).to be <= 16
  end

  it "does not let a shared cache keep the sale response that carries scan credentials" do
    record_sale(ticket_type: ticket_type)
    expect(response.headers["Cache-Control"]).to eq("private, no-store")
  end

  it "reports a suppressed address consistently after reload and stays suppressed on retry" do
    PrivacyEmailSuppression.suppress!("optout@example.test")
    order = record_sale(ticket_type: ticket_type)
    post "#{sale_path}/orders/#{order.id}/email", params: { email: " OptOut@Example.test " }, headers: headers
    expect(response).to have_http_status(:accepted)
    expect(response.parsed_body).to eq("email" => "optout@example.test", "email_status" => "suppressed")
    expect(order.message_deliveries.last.recipient).to eq("deleted@privacy.invalid")

    get "#{sale_path}/orders/#{order.id}", headers: headers
    expect(response.parsed_body).to include("email" => "optout@example.test", "email_status" => "suppressed")
  end

  it "ignores surrounding whitespace on the address already on the order" do
    order = record_sale(ticket_type: ticket_type, buyer_email: "player@example.test")
    order.update_columns(buyer_email: " Player@Example.test ")
    expect do
      post "#{sale_path}/orders/#{order.id}/email", params: { email: "player@example.test" }, headers: headers
    end.not_to change { order.reload.buyer_email }
    expect(response).to have_http_status(:accepted)
    get "#{sale_path}/orders/#{order.id}", headers: headers
    expect(response.parsed_body.fetch("email")).to eq("Player@Example.test")
  end

  it "treats reserved placeholder addresses as no buyer email and refuses to add one" do
    order = record_sale(ticket_type: ticket_type)
    %w[guest@hafapass.invalid deleted+order-1@privacy.invalid walkin@boxoffice.local].each do |placeholder|
      post "#{sale_path}/orders/#{order.id}/email", params: { email: placeholder }, headers: headers
      expect(response).to have_http_status(:unprocessable_entity)
    end
    expect(order.message_deliveries.where(template: "fulfillment_resend")).to be_empty

    order.update_columns(buyer_email: "deleted+order-#{order.id}@privacy.invalid")
    get "#{sale_path}/orders/#{order.id}", headers: headers
    expect(response.parsed_body).to include("email" => nil, "email_status" => nil)
  end
end

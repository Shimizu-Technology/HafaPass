# frozen_string_literal: true

require "rails_helper"
require "csv"

RSpec.describe "Box office cash table (sell-and-admit, recovery, locations, drawer report)", type: :request do
  let(:profile) { create(:organizer_profile, :verified) }
  let(:organization) { profile.organization }
  let(:owner) { profile.user }
  let(:event) do
    create(:event, :published, organizer_profile: profile, organization: organization,
      starts_at: 1.hour.ago, ends_at: 5.hours.from_now,
      re_entry_mode: "exit_scan", box_office_locations: ["Door", "Deal Depot"])
  end
  let!(:adult) { create(:ticket_type, event: event, name: "Adult", price_cents: 1700, quantity_available: 100) }
  let!(:child) { create(:ticket_type, event: event, name: "Child", price_cents: 1200, quantity_available: 100) }

  let(:seller_a) { create(:user, first_name: "Ana", last_name: "Cruz") }
  let(:seller_b) { create(:user, first_name: "Ben", last_name: "Santos") }
  let(:finance_user) { create(:user, first_name: "Faye", last_name: "Lim") }
  let(:manager_user) { create(:user, first_name: "Mina", last_name: "Pangelinan") }
  let(:scanner_user) { create(:user, first_name: "Sam", last_name: "Reyes") }

  let(:sale_path) { "/api/v1/organizer/events/#{event.id}/box_office" }

  def org_headers(user)
    auth_headers(user).merge("X-Organization-Id" => organization.id.to_s)
  end

  before do
    allow(EmailService).to receive(:send_order_confirmation_async)
    [seller_a, seller_b].each do |u|
      create(:organization_membership, organization: organization, user: u, role: :box_office)
      create(:event_staff_assignment, event: event, user: u, role: :box_office)
    end
    create(:organization_membership, organization: organization, user: finance_user, role: :finance)
    create(:organization_membership, organization: organization, user: manager_user, role: :manager)
    create(:organization_membership, organization: organization, user: scanner_user, role: :scanner)
    create(:event_staff_assignment, event: event, user: scanner_user, role: :scanner)
  end

  describe "sell and admit now" do
    it "atomically sells and admits tickets, updates live headcount, keeps re-entry occupancy valid, and marks the receipt Admitted" do
      post sale_path, params: {
        line_items: [{ ticket_type_id: adult.id, quantity: 2 }],
        payment_method: "door_cash",
        admit_now: true,
        sales_location: "Door"
      }, headers: org_headers(seller_a).merge("Idempotency-Key" => "box-office-admit-001")

      expect(response).to have_http_status(:created)
      body = response.parsed_body
      expect(body).to include("status" => "completed", "admitted" => true, "admitted_count" => 2, "sales_location" => "Door")
      expect(body.dig("receipt", "admitted")).to be(true)
      expect(body.dig("receipt", "admitted_count")).to eq(2)
      expect(body.dig("receipt", "admissions").size).to eq(2)
      expect(body.dig("receipt", "admissions")).to all(include("status" => "checked_in", "admitted" => true))

      order = Order.find(body.fetch("id"))
      expect(order.tickets.reload).to all(be_checked_in)
      expect(order.tickets.pluck(:occupancy_state)).to all(eq("inside"))
      expect(AdmissionAction.where(ticket_id: order.tickets.select(:id), kind: :admit, result: :accepted, actor_user: seller_a).count).to eq(2)
      expect(AuditLog.where(action: "ticket.checked_in", actor_user: seller_a, event: event).count).to eq(2)
      expect(AuditLog.where(action: "box_office.cash_sale_created", auditable: order, actor_user: seller_a).count).to eq(1)

      counts = Admissions::Counts.call(event: event)
      expect(counts).to include(admitted: 2, currently_inside: 2, live_headcount: 2)
      expect(counts[:headcount_by_day].sum { |row| row[:headcount] }).to eq(2)

      # Re-entry occupancy check: exit scan on one admitted ticket lowers live_headcount to 1,
      # and scanning the second ticket at ENTRY blocks with already_inside.
      device = Admissions::DeviceRegistrar.call(event: event, user: scanner_user, identifier: "exit-gate", name: "Exit Gate")
      manifest = Admissions::ManifestBuilder.call(event: event, actor: scanner_user)
      first_ticket, second_ticket = order.tickets.order(:id).to_a

      reconciled = Admissions::Reconciler.call(
        device: device,
        actor: scanner_user,
        actions: [
          {
            action_uuid: SecureRandom.uuid,
            sequence: 1,
            kind: "exit",
            source: "online",
            ticket_id: first_ticket.id,
            credential_hash: Digest::SHA256.hexdigest(first_ticket.scan_credential),
            manifest_version: manifest.version,
            occurred_at: (manifest.generated_at + 1.second).iso8601
          },
          {
            action_uuid: SecureRandom.uuid,
            sequence: 2,
            kind: "admit",
            source: "online",
            ticket_id: second_ticket.id,
            credential_hash: Digest::SHA256.hexdigest(second_ticket.scan_credential),
            manifest_version: manifest.version,
            occurred_at: (manifest.generated_at + 2.seconds).iso8601
          }
        ]
      )
      expect(reconciled.first.action).to have_attributes(kind: "exit", result: "accepted", reason_code: "exited")
      expect(reconciled.second.action).to have_attributes(kind: "admit", result: "conflict", reason_code: "already_inside")

      Admissions::Counts.expire_headcount_cache!(event)
      after_counts = Admissions::Counts.call(event: event)
      expect(after_counts).to include(admitted: 2, currently_inside: 1, live_headcount: 1, exits: 1)
    end

    it "rejects admit_now when the cart contains a multi-night pass ticket" do
      pass_type = create(:ticket_type, event: event, name: "Weekend Pass", price_cents: 4500, is_pass: true)
      night = create(:event, :published, organizer_profile: profile, organization: organization, starts_at: 2.days.from_now)
      pass_type.ticket_type_included_events.create!(included_event: night)

      expect {
        post sale_path, params: {
          line_items: [{ ticket_type_id: pass_type.id, quantity: 1 }],
          payment_method: "door_cash",
          admit_now: true
        }, headers: org_headers(seller_a).merge("Idempotency-Key" => "box-office-pass-admit")
      }.not_to change(Order, :count)

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to match(/multi-night pass/i)
      expect(pass_type.reload.quantity_sold).to eq(0)
    end

    it "rolls back the entire sale if admission fails" do
      allow_any_instance_of(Ticket).to receive(:check_in!).and_raise(Ticket::AdmissionError, "Simulated admission failure")

      expect {
        post sale_path, params: {
          line_items: [{ ticket_type_id: adult.id, quantity: 2 }],
          payment_method: "door_cash",
          admit_now: true
        }, headers: org_headers(seller_a).merge("Idempotency-Key" => "box-office-admit-rollback")
      }.not_to change(Order, :count)

      expect(response).to have_http_status(:unprocessable_entity)
      expect(Ticket.count).to eq(0)
      expect(Payment.count).to eq(0)
      expect(AdmissionAction.count).to eq(0)
      expect(adult.reload.quantity_sold).to eq(0)
    end
  end

  describe "server-side recovery by idempotency key" do
    it "recovers a completed cash sale for any box-office staffer without sessionStorage and keeps idempotency conflict checks" do
      key = "box-office-recover-#{SecureRandom.hex(8)}"
      post sale_path, params: {
        line_items: [{ ticket_type_id: adult.id, quantity: 1 }],
        payment_method: "door_cash",
        admit_now: true,
        sales_location: "Deal Depot"
      }, headers: org_headers(seller_a).merge("Idempotency-Key" => key)
      expect(response).to have_http_status(:created)
      order_id = response.parsed_body.fetch("id")

      # Second staffer recovers by Idempotency-Key header
      get "#{sale_path}/recover", headers: org_headers(seller_b).merge("Idempotency-Key" => key)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include("found" => true)
      expect(response.parsed_body.dig("order", "id")).to eq(order_id)
      expect(response.parsed_body.dig("order", "sales_location")).to eq("Deal Depot")
      expect(response.parsed_body.dig("order", "receipt", "admitted")).to be(true)

      # Also works via query param
      get "#{sale_path}/recover", params: { idempotency_key: key }, headers: org_headers(seller_b)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("order", "id")).to eq(order_id)

      # Unknown key returns found: false
      get "#{sale_path}/recover", params: { idempotency_key: "box-office-never-existed" }, headers: org_headers(seller_b)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to eq("found" => false, "order" => nil)

      # Another event never sees this key
      other_event = create(:event, :published, organizer_profile: profile, organization: organization)
      get "/api/v1/organizer/events/#{other_event.id}/box_office/recover",
        params: { idempotency_key: key }, headers: org_headers(owner)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to eq("found" => false, "order" => nil)

      # Re-POSTing same key with changed admit_now conflicts (existing idempotency preserved)
      post sale_path, params: {
        line_items: [{ ticket_type_id: adult.id, quantity: 1 }],
        payment_method: "door_cash",
        admit_now: false,
        sales_location: "Deal Depot"
      }, headers: org_headers(seller_a).merge("Idempotency-Key" => key)
      expect(response).to have_http_status(:conflict)
    end
  end

  describe "sales locations" do
    it "configures locations on an event and stores them on cash, Clover card, and online door-card sales" do
      patch "/api/v1/organizer/events/#{event.id}",
        params: { box_office_locations: ["Door", "Deal Depot", "Main Gate"] },
        headers: org_headers(owner)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("box_office_locations")).to eq(["Door", "Deal Depot", "Main Gate"])

      # Default location when omitted
      post sale_path, params: {
        line_items: [{ ticket_type_id: adult.id, quantity: 1 }],
        payment_method: "door_cash"
      }, headers: org_headers(seller_a)
      expect(response).to have_http_status(:created)
      expect(Order.find(response.parsed_body.fetch("id")).sales_location).to eq("Door")

      # Explicit location (case-insensitive normalization)
      post sale_path, params: {
        line_items: [{ ticket_type_id: adult.id, quantity: 1 }],
        payment_method: "door_cash",
        sales_location: "deal depot"
      }, headers: org_headers(seller_a)
      expect(response).to have_http_status(:created)
      expect(Order.find(response.parsed_body.fetch("id")).sales_location).to eq("Deal Depot")

      # Unknown location rejected
      post sale_path, params: {
        line_items: [{ ticket_type_id: adult.id, quantity: 1 }],
        payment_method: "door_cash",
        sales_location: "Not A Location"
      }, headers: org_headers(seller_a)
      expect(response).to have_http_status(:unprocessable_entity)

      # Clover card-present sale stores location
      create(:card_present_account, :verified, organization: organization)
      post sale_path, params: {
        line_items: [{ ticket_type_id: adult.id, quantity: 1 }],
        payment_method: "door_card",
        sales_location: "Main Gate"
      }, headers: org_headers(seller_a).merge("Idempotency-Key" => "clover-loc-1")
      expect(response).to have_http_status(:created)
      expect(Order.find(response.parsed_body.fetch("id")).sales_location).to eq("Main Gate")

      # Online door-card sale stores location
      event.update!(online_door_card_enabled: true)
      allow(StripeService).to receive(:payment_enabled?).and_return(true)
      allow(StripeService).to receive(:payment_mode).and_return("test")
      allow(StripeService).to receive(:create_door_checkout_session) do |payment:, expires_at:, **|
        session_id = "cs_#{payment.provider_environment}_loc999"
        Struct.new(:id, :livemode, :amount_total, :currency, :expires_at, :status, :url).new(
          session_id, payment.provider_environment == "live", payment.amount_cents, payment.currency, expires_at.to_i, "open",
          "https://checkout.stripe.com/c/pay/#{session_id}"
        )
      end
      post "/api/v1/organizer/events/#{event.id}/box_office_card_sales",
        params: {
          line_items: [{ ticket_type_id: adult.id, quantity: 1 }],
          payment_method: "door_card_link",
          sales_location: "Deal Depot"
        },
        headers: org_headers(seller_a).merge("Idempotency-Key" => "box-office-onlinecardloc99999")
      expect(response).to have_http_status(:ok), response.body
      expect(Order.find(response.parsed_body.fetch("id")).sales_location).to eq("Deal Depot")
    end
  end

  describe "drawer report and CSV export authorization" do
    before do
      post sale_path, params: {
        line_items: [{ ticket_type_id: adult.id, quantity: 2 }],
        payment_method: "door_cash",
        sales_location: "Door"
      }, headers: org_headers(seller_a)
      post sale_path, params: {
        line_items: [{ ticket_type_id: child.id, quantity: 1 }],
        payment_method: "door_cash",
        sales_location: "Deal Depot"
      }, headers: org_headers(seller_b)
    end

    it "shows all sellers to owner, manager and finance, only own sales to box_office seller, and forbids scanner" do
      [owner, manager_user, finance_user].each do |privileged|
        get "#{sale_path}/drawer_report", headers: org_headers(privileged)
        expect(response).to have_http_status(:ok)
        body = response.parsed_body
        expect(body["scope"]).to eq("all")
        expect(body.dig("totals", "orders_count")).to eq(2)
        expect(body.dig("totals", "cash_cents")).to eq(4600)
        expect(body.fetch("by_seller").size).to eq(2)
        expect(body.fetch("by_location").size).to eq(2)
      end

      # Seller A sees ONLY their own sales even if passing seller_b's id
      get "#{sale_path}/drawer_report", params: { seller_id: seller_b.id }, headers: org_headers(seller_a)
      expect(response).to have_http_status(:ok)
      body = response.parsed_body
      expect(body["scope"]).to eq("own")
      expect(body.dig("totals", "orders_count")).to eq(1)
      expect(body.dig("totals", "cash_cents")).to eq(3400)
      expect(body.fetch("by_seller").map { |r| r["seller_id"] }).to eq([seller_a.id])

      # Scanner is forbidden
      get "#{sale_path}/drawer_report", headers: org_headers(scanner_user)
      expect(response).to have_http_status(:forbidden)
    end

    it "exports drawer report CSV and records the box_office.drawer_report_exported audit action" do
      expect {
        get "#{sale_path}/drawer_report_export", headers: org_headers(finance_user)
      }.to change { AuditLog.where(action: "box_office.drawer_report_exported", event: event, actor_user: finance_user).count }.by(1)

      expect(response).to have_http_status(:ok)
      expect(response.media_type).to eq("text/csv")
      parsed = CSV.parse(response.body)
      expect(parsed.first).to eq(Commerce::DrawerReport::CSV_HEADER)
      expect(parsed.map(&:first)).to include("By seller", "By location", "Total")
    end
  end
end

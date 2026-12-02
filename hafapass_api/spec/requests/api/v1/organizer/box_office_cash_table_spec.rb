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
    it "atomically sells and admits tickets, invalidates a prewarmed headcount cache, keeps re-entry occupancy valid, and marks the receipt Admitted" do
      memory_cache = ActiveSupport::Cache::MemoryStore.new
      allow(Rails).to receive(:cache).and_return(memory_cache)

      # Prewarm the headcount cache BEFORE the sale so the test proves post-commit
      # invalidation updates headcount_by_day without manual cache clearing.
      before_counts = Admissions::Counts.call(event: event)
      expect(before_counts).to include(admitted: 0, currently_inside: 0, live_headcount: 0)
      expect(before_counts[:headcount_by_day].sum { |row| row[:headcount] }).to eq(0)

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

      after_counts = Admissions::Counts.call(event: event)
      expect(after_counts).to include(admitted: 2, currently_inside: 1, live_headcount: 1, exits: 1)
    end

    it "refuses admit_now at non-admitting retail locations and keeps off-site presales issued" do
      expect {
        post sale_path, params: {
          line_items: [{ ticket_type_id: adult.id, quantity: 1 }],
          payment_method: "door_cash",
          admit_now: true,
          sales_location: "Deal Depot"
        }, headers: org_headers(seller_a).merge("Idempotency-Key" => "box-office-deal-depot-admit-refused")
      }.not_to change(Order, :count)

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to match(/not enabled for Deal Depot/i)

      # Selling at Deal Depot with admit_now off completes the presale as issued
      post sale_path, params: {
        line_items: [{ ticket_type_id: adult.id, quantity: 2 }],
        payment_method: "door_cash",
        admit_now: false,
        sales_location: "Deal Depot"
      }, headers: org_headers(seller_a).merge("Idempotency-Key" => "box-office-deal-depot-presale")

      expect(response).to have_http_status(:created)
      order = Order.find(response.parsed_body.fetch("id"))
      expect(order.sales_location).to eq("Deal Depot")
      expect(order.tickets.reload).to all(be_issued)
      expect(response.parsed_body).to include("admitted" => false, "admitted_count" => 0)
    end

    it "enforces the admission window server-side so presales days before the event cannot admit early" do
      presale_event = create(:event, :published, organizer_profile: profile, organization: organization,
        doors_open_at: 3.days.from_now - 1.hour, starts_at: 3.days.from_now, ends_at: 3.days.from_now + 6.hours,
        box_office_locations: [{ "name" => "Door", "admits_at_door" => true }, { "name" => "Deal Depot", "admits_at_door" => false }])
      presale_ticket = create(:ticket_type, event: presale_event, name: "Adult", price_cents: 1700, quantity_available: 100)
      create(:event_staff_assignment, event: presale_event, user: seller_a, role: :box_office)

      expect {
        post "/api/v1/organizer/events/#{presale_event.id}/box_office", params: {
          line_items: [{ ticket_type_id: presale_ticket.id, quantity: 1 }],
          payment_method: "door_cash",
          admit_now: true,
          sales_location: "Door"
        }, headers: org_headers(seller_a).merge("Idempotency-Key" => "box-office-early-window-refused")
      }.not_to change(Order, :count)

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to match(/opens at/i)

      # Explicit admit_now: false succeeds and leaves tickets issued for event day
      post "/api/v1/organizer/events/#{presale_event.id}/box_office", params: {
        line_items: [{ ticket_type_id: presale_ticket.id, quantity: 1 }],
        payment_method: "door_cash",
        admit_now: false,
        sales_location: "Door"
      }, headers: org_headers(seller_a).merge("Idempotency-Key" => "box-office-early-presale-ok")

      expect(response).to have_http_status(:created)
      expect(Order.find(response.parsed_body.fetch("id")).tickets.sole).to be_issued

      # After event ends, admit_now is also refused (door admission closed)
      ended_event = create(:event, :published, organizer_profile: profile, organization: organization,
        doors_open_at: 8.hours.ago, starts_at: 7.hours.ago, ends_at: 1.hour.ago,
        box_office_locations: [{ "name" => "Door", "admits_at_door" => true }])
      ended_ticket = create(:ticket_type, event: ended_event, name: "Adult", price_cents: 1700, quantity_available: 100)
      create(:event_staff_assignment, event: ended_event, user: seller_a, role: :box_office)

      expect {
        post "/api/v1/organizer/events/#{ended_event.id}/box_office", params: {
          line_items: [{ ticket_type_id: ended_ticket.id, quantity: 1 }],
          payment_method: "door_cash",
          admit_now: true,
          sales_location: "Door"
        }, headers: org_headers(seller_a).merge("Idempotency-Key" => "box-office-ended-window-refused")
      }.not_to change(Order, :count)

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to match(/door admission is closed/i)
    end

    it "rejects admit_now for tickets requiring door verification (door_check_mode: verify)" do
      verify_type = create(:ticket_type, event: event, name: "VIP ID Check", price_cents: 5000,
        quantity_available: 50, door_check_mode: "verify")

      expect {
        post sale_path, params: {
          line_items: [{ ticket_type_id: verify_type.id, quantity: 1 }],
          payment_method: "door_cash",
          admit_now: true,
          sales_location: "Door"
        }, headers: org_headers(seller_a).merge("Idempotency-Key" => "box-office-verify-admit-refused")
      }.not_to change(Order, :count)

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to match(/door verification/i)

      post sale_path, params: {
        line_items: [{ ticket_type_id: verify_type.id, quantity: 1 }],
        payment_method: "door_cash",
        admit_now: false,
        sales_location: "Door"
      }, headers: org_headers(seller_a).merge("Idempotency-Key" => "box-office-verify-issued")

      expect(response).to have_http_status(:created)
      expect(Order.find(response.parsed_body.fetch("id")).tickets.sole).to be_issued
    end

    it "rejects admit_now outside the included nights’ door windows" do
      pass_type = create(:ticket_type, event: event, name: "Weekend Pass", price_cents: 4500, is_pass: true)
      night = create(:event, :published, organizer_profile: profile, organization: organization, starts_at: 2.days.from_now)
      pass_type.ticket_type_included_events.create!(included_event: night)
      create(:event_staff_assignment, event: night, user: seller_a, role: :box_office)

      expect {
        post sale_path, params: {
          line_items: [{ ticket_type_id: pass_type.id, quantity: 1 }],
          payment_method: "door_cash",
          admit_now: true
        }, headers: org_headers(seller_a).merge("Idempotency-Key" => "box-office-pass-admit")
      }.not_to change(Order, :count)

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to match(/no shared included night open/i)
      expect(pass_type.reload.quantity_sold).to eq(0)
    end

    [1, 4].each do |admissions|
      it "admits all #{admissions} pass admissions for tonight, preserving the other night's tickets and capacity" do
        tonight = create(:event, :published, organizer_profile: profile, organization: organization,
          starts_at: 1.hour.ago, ends_at: 3.hours.from_now, max_capacity: admissions)
        tomorrow = create(:event, :published, organizer_profile: profile, organization: organization,
          starts_at: 1.day.from_now, max_capacity: admissions)
        pass_type = create(:ticket_type, event: event, name: "Weekend Pass", price_cents: 4500,
          is_pass: true, admissions_per_night: admissions)
        [tonight, tomorrow].each_with_index do |night, index|
          pass_type.ticket_type_included_events.create!(included_event: night, position: index)
        end
        create(:event_staff_assignment, event: tonight, user: seller_a, role: :box_office)
        other_pass = create(:ticket_type, event: event, is_pass: true, name: "Single-night Pass")
        other_pass.ticket_type_included_events.create!(included_event: tonight)

        get "/api/v1/organizer/events/#{event.id}", headers: org_headers(seller_a)
        body = response.parsed_body
        expect(body.fetch("box_office_pass_capacity_groups")).to include(
          a_hash_including("ticket_type_ids" => contain_exactly(pass_type.id, other_pass.id), "remaining" => admissions)
        )
        row = body.fetch("ticket_types").find { |type| type.fetch("id") == pass_type.id }
        expect(row.fetch("box_office_admit_windows").sole).to include("event_id" => tonight.id)

        params = { line_items: [{ ticket_type_id: pass_type.id, quantity: 1 }], payment_method: "door_cash",
          admit_now: true, sales_location: "Door" }
        headers = org_headers(seller_a).merge("Idempotency-Key" => "tonight-pass-#{admissions}")
        post sale_path, params: params, headers: headers

        expect(response).to have_http_status(:created)
        expect(response.parsed_body).to include("admitted" => false, "admitted_count" => admissions)
        order = Order.find(response.parsed_body.fetch("id"))
        expect(order.tickets.find_by!(event: event)).to be_issued
        expect(order.tickets.where(event: tonight).pluck(:status)).to eq(["checked_in"] * admissions)
        expect(order.tickets.where(event: tomorrow).pluck(:status)).to eq(["issued"] * admissions)
        expect(AdmissionAction.where(ticket_id: order.tickets.select(:id)).pluck(:event_id)).to eq([tonight.id] * admissions)
        expect(EventCapacity.committed_for_events([event, tonight, tomorrow], at: Time.current))
          .to eq(event.id => 1, tonight.id => admissions, tomorrow.id => admissions)

        post sale_path, params: params, headers: headers
        expect(response).to have_http_status(:ok)
        expect(AdmissionAction.where(ticket_id: order.tickets.select(:id)).count).to eq(admissions)

        post sale_path, params: params, headers: headers.merge("Idempotency-Key" => "second-tonight-pass")
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body).to include("code" => "stock_unavailable", "terminal_state" => "failed")
      end
    end

    it "flags a scoped required waiver and rolls back a cash sell-and-admit" do
      create(:event_waiver, event: event, required: true, active: true, ticket_type_ids: [adult.id])
      create(:event_waiver, event: event, required: false, active: true, ticket_type_ids: [child.id])

      get "/api/v1/organizer/events/#{event.id}", headers: org_headers(seller_a)
      flags = response.parsed_body.fetch("ticket_types").to_h { |type| [type["id"], type["box_office_waiver_required"]] }
      expect(flags).to include(adult.id => true, child.id => false)

      params = { line_items: [{ ticket_type_id: adult.id, quantity: 1 }], admit_now: true, payment_method: "door_cash", sales_location: "Door" }
      expect do
        post sale_path, params: params, headers: org_headers(seller_a).merge("Idempotency-Key" => "requires-waiver-admit")
      end.not_to change(Order, :count)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to eq(I18n.t("box_office.admit_now_waiver_required"))
      expect(adult.reload.quantity_sold).to eq(0)

      post sale_path, params: params.merge(admit_now: false), headers: org_headers(seller_a).merge("Idempotency-Key" => "requires-waiver-sale")
      expect(response).to have_http_status(:created)
      expect(Order.find(response.parsed_body.fetch("id")).tickets.sole).to be_issued
    end

    %i[selling_event included_night].each do |waiver_scope|
      it "refuses pass sell-and-admit for a required waiver on its #{waiver_scope}" do
        tonight = create(:event, :published, organizer_profile: profile, organization: organization,
          starts_at: 1.hour.ago, ends_at: 3.hours.from_now)
        pass = create(:ticket_type, event: event, is_pass: true, admissions_per_night: 3)
        pass.ticket_type_included_events.create!(included_event: tonight)
        create(:event_staff_assignment, event: tonight, user: seller_a, role: :box_office)
        create(:event_waiver, event: waiver_scope == :selling_event ? event : tonight, required: true, active: true)

        get "/api/v1/organizer/events/#{event.id}", headers: org_headers(seller_a)
        expect(response.parsed_body.fetch("ticket_types").find { |type| type["id"] == pass.id })
          .to include("box_office_waiver_required" => true)

        expect do
          post sale_path, params: { line_items: [{ ticket_type_id: pass.id, quantity: 1 }],
            admit_now: true, payment_method: "door_cash", sales_location: "Door" },
            headers: org_headers(seller_a).merge("Idempotency-Key" => "pass-waiver-#{waiver_scope}")
        end.not_to change(AdmissionAction, :count)
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body.fetch("error")).to eq(I18n.t("box_office.admit_now_waiver_required"))
        expect(pass.reload.quantity_sold).to eq(0)
      end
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
    it "returns explicit recovery state and filtered receipt without raw ticket or display credentials" do
      key = "box-office-recover-#{SecureRandom.hex(8)}"
      post sale_path, params: {
        line_items: [{ ticket_type_id: adult.id, quantity: 1 }],
        payment_method: "door_cash",
        admit_now: true,
        sales_location: "Door"
      }, headers: org_headers(seller_a).merge("Idempotency-Key" => key)
      expect(response).to have_http_status(:created)
      order_id = response.parsed_body.fetch("id")

      # Second staffer recovers by Idempotency-Key header (amount hidden without :view_finance)
      get "#{sale_path}/recover", headers: org_headers(seller_b).merge("Idempotency-Key" => key)
      expect(response).to have_http_status(:ok)
      body = response.parsed_body
      expect(body).to include(
        "found" => true,
        "state" => "completed",
        "order_id" => order_id,
        "sales_location" => "Door",
        "payment_method" => "door_cash"
      )
      expect(body).not_to have_key("order")
      expect(body).not_to have_key("tickets")
      expect(body.dig("receipt", "admitted")).to be(true)
      expect(body.fetch("receipt")).not_to have_key("total_cents")
      expect(body.dig("receipt", "email_available")).to be(false)
      expect(response.body).not_to include("display_credential")

      # Original seller and manager DO see total_cents and can add walk-in email on recovery
      [seller_a, manager_user, owner].each do |privileged|
        get "#{sale_path}/recover", headers: org_headers(privileged).merge("Idempotency-Key" => key)
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body.dig("receipt", "total_cents")).to eq(adult.price_cents)
        expect(response.parsed_body.dig("receipt", "email_available")).to be(true)
      end

      # Also works via query param
      get "#{sale_path}/recover", params: { idempotency_key: key }, headers: org_headers(seller_b)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include("state" => "completed", "order_id" => order_id)

      # Unknown key returns state: not_found
      get "#{sale_path}/recover", params: { idempotency_key: "box-office-never-existed" }, headers: org_headers(seller_b)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include("found" => false, "state" => "not_found", "order_id" => nil, "receipt" => nil)

      # Another event never sees this key
      other_event = create(:event, :published, organizer_profile: profile, organization: organization)
      get "/api/v1/organizer/events/#{other_event.id}/box_office/recover",
        params: { idempotency_key: key }, headers: org_headers(owner)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include("found" => false, "state" => "not_found", "order_id" => nil, "receipt" => nil)

      # Re-POSTing same key with changed admit_now conflicts (existing idempotency preserved)
      post sale_path, params: {
        line_items: [{ ticket_type_id: adult.id, quantity: 1 }],
        payment_method: "door_cash",
        admit_now: false,
        sales_location: "Door"
      }, headers: org_headers(seller_a).merge("Idempotency-Key" => key)
      expect(response).to have_http_status(:conflict)
    end

    %w[box-office-cash box-office-clover].each do |namespace|
      it "keeps a processing #{namespace} key unresolved and reports it failed after rejection" do
        key = SecureRandom.uuid
        claim = CheckoutAttempt.claim!(key_digest: Digest::SHA256.hexdigest("#{namespace}/#{key}"), request_digest: "a" * 64)
        headers = org_headers(seller_b).merge("Idempotency-Key" => key)

        get "#{sale_path}/recover", headers: headers
        expect(response.parsed_body).to include(
          "found" => true, "state" => "outcome_unknown", "reason" => "in_progress", "order_id" => nil, "receipt" => nil
        )

        claim.attempt.reject!(claim.lease_token)
        get "#{sale_path}/recover", headers: headers
        expect(response.parsed_body).to include("found" => true, "state" => "failed", "order_id" => nil, "receipt" => nil)
      end
    end

    it "recovers a committed Clover reservation before its terminal attempt is recorded" do
      key = SecureRandom.uuid
      digest = Digest::SHA256.hexdigest("box-office-clover/#{key}")
      order = create(:order, :pending, source: "box_office", payment_method: "door_card",
        event: event, sold_by: seller_a, checkout_key_digest: digest)
      create(:payment, order: order, provider: "boh_clover", status: :pending)
      CheckoutAttempt.create!(checkout_key_digest: digest, request_digest: "a" * 64, status: :reserved, order: order)

      get "#{sale_path}/recover", headers: org_headers(seller_b).merge("Idempotency-Key" => key)
      expect(response.parsed_body).to include(
        "found" => true, "state" => "outcome_unknown", "order_id" => order.id, "payment_method" => "door_card",
        "card_present_payment" => nil, "receipt" => nil
      )

      other_event = create(:event, :published, organizer_profile: profile)
      get "/api/v1/organizer/events/#{other_event.id}/box_office/recover",
        headers: org_headers(owner).merge("Idempotency-Key" => key)
      expect(response.parsed_body).to include("state" => "not_found", "order_id" => nil)
    end

    it "reports older orders without a recorded location as Unspecified in replay, recovery and receipts" do
      key = SecureRandom.uuid
      params = { line_items: [{ ticket_type_id: adult.id, quantity: 1 }], payment_method: "door_cash" }
      headers = org_headers(seller_a).merge("Idempotency-Key" => key)

      post sale_path, params: params, headers: headers
      order_id = response.parsed_body.fetch("id")
      Order.find(order_id).update_columns(sales_location: nil)

      post sale_path, params: params, headers: headers
      expect(response.parsed_body).to include("sales_location" => "Unspecified")
      expect(response.parsed_body.fetch("receipt")).to include("sales_location" => "Unspecified")

      get "#{sale_path}/recover", headers: headers
      expect(response.parsed_body).to include("sales_location" => "Unspecified")
      expect(response.parsed_body.fetch("receipt")).to include("sales_location" => "Unspecified")

      get "#{sale_path}/orders", headers: headers
      expect(response.parsed_body.fetch("orders").sole).to include("sales_location" => "Unspecified")
    end

    it "returns pending_payment, outcome_unknown, and failed states without releasing receipts for unresolved card sales" do
      # 1) Pending Stripe online door-card reservation
      stripe_key = "box-office-pending-#{SecureRandom.hex(8)}"
      key_digest = Digest::SHA256.hexdigest("online-door/#{stripe_key}")
      pending_order = create(:order, :pending, event: event, sold_by: seller_a, source: "box_office",
        payment_method: "door_card_link", sales_location: "Door", checkout_key_digest: key_digest,
        expires_at: 20.minutes.from_now)
      create(:payment, order: pending_order, provider: "stripe", status: :pending, amount_cents: pending_order.total_cents)
      CheckoutAttempt.create!(checkout_key_digest: key_digest, request_digest: "a" * 64, status: :reserved, order: pending_order)

      get "#{sale_path}/recover", headers: org_headers(seller_a).merge("Idempotency-Key" => stripe_key)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include(
        "found" => true,
        "state" => "pending_payment",
        "order_id" => pending_order.id,
        "payment_method" => "door_card_link",
        "card_sale_accessible" => true,
        "receipt" => nil
      )

      # Another ordinary box_office seller sees pending_payment but cannot hijack seller_a's card sale
      get "#{sale_path}/recover", headers: org_headers(seller_b).merge("Idempotency-Key" => stripe_key)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include(
        "state" => "pending_payment",
        "card_sale_accessible" => false,
        "receipt" => nil
      )

      # 2) Clover card-present attempt with unknown outcome
      account = create(:card_present_account, :verified, organization: organization)
      clover_unknown_key = "box-office-clover-unknown-#{SecureRandom.hex(6)}"
      clover_order = create(:order, :pending, event: event, sold_by: seller_a, source: "box_office",
        payment_method: "door_card", sales_location: "Door")
      clover_payment = create(:payment, order: clover_order, provider: account.provider, status: :pending, amount_cents: clover_order.total_cents)
      CardPresentPaymentAttempt.create!(
        organization: organization, event: event, order: clover_order, payment: clover_payment,
        card_present_account: account, initiated_by_user: seller_a, provider: account.provider,
        idempotency_key: clover_unknown_key, external_payment_id: SecureRandom.hex(8),
        amount_cents: clover_order.total_cents, currency: "usd", status: :result_unknown, initiated_at: Time.current
      )

      get "#{sale_path}/recover", headers: org_headers(seller_a).merge("Idempotency-Key" => clover_unknown_key)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include(
        "found" => true,
        "state" => "outcome_unknown",
        "order_id" => clover_order.id,
        "receipt" => nil
      )
      expect(response.parsed_body.dig("card_present_payment", "reconciliation_required")).to be(true)

      # 3) Failed Clover attempt
      clover_failed_key = "box-office-clover-failed-#{SecureRandom.hex(6)}"
      failed_order = create(:order, :cancelled, event: event, sold_by: seller_a, source: "box_office",
        payment_method: "door_card", sales_location: "Door")
      failed_payment = create(:payment, order: failed_order, provider: account.provider, status: :failed, amount_cents: failed_order.total_cents)
      CardPresentPaymentAttempt.create!(
        organization: organization, event: event, order: failed_order, payment: failed_payment,
        card_present_account: account, initiated_by_user: seller_a, provider: account.provider,
        idempotency_key: clover_failed_key, external_payment_id: SecureRandom.hex(8),
        amount_cents: failed_order.total_cents, currency: "usd", status: :failed, initiated_at: Time.current
      )

      get "#{sale_path}/recover", headers: org_headers(seller_a).merge("Idempotency-Key" => clover_failed_key)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include(
        "found" => true,
        "state" => "failed",
        "order_id" => failed_order.id,
        "receipt" => nil
      )

      # 4) Terminal succeeded on an expired/unfulfilled order MUST report outcome_unknown, never failed,
      # and retrying POST with that key MUST return 502 reconciliation_required (never 200 OK).
      clover_mismatch_key = "box-office-clover-mismatch-#{SecureRandom.hex(6)}"
      mismatch_order = create(:order, :expired, event: event, sold_by: seller_a, source: "box_office",
        payment_method: "door_card", sales_location: "Door")
      create(:order_item, order: mismatch_order, ticket_type: adult, unit_price_cents: adult.price_cents, quantity: 1, fee_cents: 0)
      mismatch_payment = create(:payment, :succeeded, order: mismatch_order, provider: account.provider,
        amount_cents: mismatch_order.total_cents)
      CardPresentPaymentAttempt.create!(
        organization: organization, event: event, order: mismatch_order, payment: mismatch_payment,
        card_present_account: account, initiated_by_user: seller_a, provider: account.provider,
        idempotency_key: clover_mismatch_key, external_payment_id: SecureRandom.hex(8),
        amount_cents: mismatch_order.total_cents, currency: "usd", status: :succeeded, initiated_at: Time.current
      )

      get "#{sale_path}/recover", headers: org_headers(seller_a).merge("Idempotency-Key" => clover_mismatch_key)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include(
        "found" => true,
        "state" => "outcome_unknown",
        "order_id" => mismatch_order.id,
        "receipt" => nil
      )
      expect(response.parsed_body.dig("card_present_payment", "reconciliation_required")).to be(true)

      post sale_path, params: {
        line_items: [{ ticket_type_id: adult.id, quantity: 1 }],
        payment_method: "door_card",
        sales_location: "Door"
      }, headers: org_headers(seller_a).merge("Idempotency-Key" => clover_mismatch_key)
      expect(response).to have_http_status(:bad_gateway)
      expect(response.parsed_body).to include(
        "order_id" => mismatch_order.id,
        "payment_status" => "succeeded",
        "reconciliation_required" => true
      )
    end

    it "replays existing cash and Clover sales by idempotency key before new-sale location, window, or account checks" do
      # Cash sale with admit_now at Door, then Door is removed and window closes
      cash_key = "box-office-cash-replay-after-edit-#{SecureRandom.hex(4)}"
      cash_params = {
        line_items: [{ ticket_type_id: adult.id, quantity: 1 }],
        payment_method: "door_cash",
        admit_now: true,
        sales_location: "Door"
      }
      post sale_path, params: cash_params, headers: org_headers(seller_a).merge("Idempotency-Key" => cash_key)
      expect(response).to have_http_status(:created)
      cash_order_id = response.parsed_body.fetch("id")

      # Clover sale at Deal Depot, then Deal Depot is removed and account is disabled
      account = create(:card_present_account, :verified, organization: organization)
      clover_key = "box-office-clover-replay-after-edit-#{SecureRandom.hex(4)}"
      clover_params = {
        line_items: [{ ticket_type_id: adult.id, quantity: 1 }],
        payment_method: "door_card",
        sales_location: "Deal Depot"
      }
      post sale_path, params: clover_params, headers: org_headers(seller_a).merge("Idempotency-Key" => clover_key)
      expect(response).to have_http_status(:created)
      clover_order_id = response.parsed_body.fetch("id")

      # Mutate event locations, close admission window, and mark card account unverified
      event.update!(
        box_office_locations: [{ "name" => "Side Gate", "admits_at_door" => false }],
        doors_open_at: 8.hours.ago,
        starts_at: 7.hours.ago,
        ends_at: 1.hour.ago
      )
      account.update!(status: :onboarding)

      # Retrying the saved cash sale replays cleanly (200 OK)
      expect {
        post sale_path, params: cash_params, headers: org_headers(seller_a).merge("Idempotency-Key" => cash_key)
      }.not_to change(Order, :count)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("id")).to eq(cash_order_id)

      # Retrying the saved Clover sale replays cleanly (200 OK)
      expect {
        post sale_path, params: clover_params, headers: org_headers(seller_a).merge("Idempotency-Key" => clover_key)
      }.not_to change(Order, :count)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("id")).to eq(clover_order_id)
    end

    it "withholds credentials for transferred and access-blocked tickets on recovery" do
      key = "box-office-cred-filter-#{SecureRandom.hex(8)}"
      post sale_path, params: {
        line_items: [{ ticket_type_id: adult.id, quantity: 2 }],
        payment_method: "door_cash",
        admit_now: false,
        sales_location: "Door"
      }, headers: org_headers(seller_a).merge("Idempotency-Key" => key)
      expect(response).to have_http_status(:created)

      order = Order.find(response.parsed_body.fetch("id"))
      transferred_ticket, kept_ticket = order.tickets.order(:id).to_a
      transferred_ticket.update!(holder_user: create(:user))

      get "#{sale_path}/recover", headers: org_headers(seller_b).merge("Idempotency-Key" => key)
      expect(response).to have_http_status(:ok)
      body = response.parsed_body
      expect(body.dig("receipt", "admissions").pluck("id")).to eq([kept_ticket.id])
      expect(response.body).not_to include(transferred_ticket.scan_credential)
      expect(response.body).not_to include(transferred_ticket.display_credential)
      expect(response.body).not_to include(kept_ticket.display_credential)

      # Access-blocked order (open dispute) withholds every credential
      Dispute.create!(order: order, payment: order.payments.sole, provider: "stripe",
        provider_dispute_id: "dp_#{SecureRandom.hex(6)}", status: :open,
        amount_cents: order.total_cents, currency: "usd", opened_at: Time.current)
      get "#{sale_path}/recover", headers: org_headers(seller_b).merge("Idempotency-Key" => key)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("receipt", "admissions")).to eq([])
      expect(response.body).not_to include(kept_ticket.scan_credential)
      expect(response.body).not_to include(transferred_ticket.scan_credential)
    end
  end

  describe "sales locations" do
    it "rejects an object and the reserved historical location name without changing the event" do
      path = "/api/v1/organizer/events/#{event.id}"
      original = event.box_office_locations
      headers = org_headers(owner)

      patch path, params: { box_office_locations: { name: "Door", admits_at_door: false } }, headers: headers, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("errors")).to include(/must be a list of location names/)

      patch path, params: { box_office_locations: [{ name: " unspecified ", admits_at_door: false }] }, headers: headers, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("errors")).to include(/reserved name Unspecified/)
      expect(event.reload.box_office_locations).to eq(original)
    end

    it "configures locations with admits_at_door flags on an event and stores them on cash, Clover card, and online door-card sales" do
      patch "/api/v1/organizer/events/#{event.id}",
        params: {
          box_office_locations: [
            { name: "Door", admits_at_door: true },
            { name: "Deal Depot", admits_at_door: false },
            { name: "Main Gate", admits_at_door: true }
          ]
        },
        headers: org_headers(owner)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("box_office_locations")).to eq([
        { "name" => "Door", "admits_at_door" => true },
        { "name" => "Deal Depot", "admits_at_door" => false },
        { "name" => "Main Gate", "admits_at_door" => true }
      ])
      expect(response.parsed_body.fetch("box_office_admit_window")).to include("open" => true)

      # Legacy string list defaults admits_at_door true ONLY for Door
      patch "/api/v1/organizer/events/#{event.id}",
        params: { box_office_locations: ["Door", "Deal Depot", "Main Gate"] },
        headers: org_headers(owner)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("box_office_locations")).to eq([
        { "name" => "Door", "admits_at_door" => true },
        { "name" => "Deal Depot", "admits_at_door" => false },
        { "name" => "Main Gate", "admits_at_door" => false }
      ])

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

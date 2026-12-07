# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Box office undo last sale", type: :request do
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
  let!(:under_five) { create(:ticket_type, event: event, name: "Under 5", price_cents: 0, quantity_available: 100) }

  let(:seller_a) { create(:user, first_name: "Ana", last_name: "Cruz") }
  let(:seller_b) { create(:user, first_name: "Ben", last_name: "Santos") }
  let(:scanner_user) { create(:user, first_name: "Sam", last_name: "Reyes") }

  let(:sale_path) { "/api/v1/organizer/events/#{event.id}/box_office" }
  let(:undo_path) { "/api/v1/organizer/events/#{event.id}/box_office_undo" }

  def org_headers(user)
    auth_headers(user).merge("X-Organization-Id" => organization.id.to_s)
  end

  def sell(user, items, admit_now: true, key: SecureRandom.hex(6))
    post sale_path, params: { line_items: items, payment_method: "door_cash", admit_now: admit_now, sales_location: "Door" },
      headers: org_headers(user).merge("Idempotency-Key" => key)
    expect(response).to have_http_status(:created), response.body
    Order.find(response.parsed_body.fetch("id"))
  end

  def undo(user, order)
    post undo_path, params: { order_id: order.id }, headers: org_headers(user)
  end

  before do
    allow(EmailService).to receive(:send_order_confirmation_async)
    allow(EmailService).to receive(:send_refund_notification_async)
    allow(StripeService).to receive(:refund_payment).and_raise("Cash must not use a provider refund")
    [seller_a, seller_b].each do |user|
      create(:organization_membership, organization: organization, user: user, role: :box_office)
      create(:event_staff_assignment, event: event, user: user, role: :box_office)
    end
    create(:organization_membership, organization: organization, user: scanner_user, role: :scanner)
    create(:event_staff_assignment, event: event, user: scanner_user, role: :scanner)
  end

  it "voids a sell-and-admit cash sale: reverses admission, returns inventory, and records a cash return" do
    order = sell(seller_a, [{ ticket_type_id: adult.id, quantity: 2 }])
    expect(order.tickets).to all(be_checked_in)
    expect(adult.reload.quantity_sold).to eq(2)

    get undo_path, headers: org_headers(seller_a)
    sale = response.parsed_body.fetch("sale")
    expect(sale).to include("order_id" => order.id, "can_undo" => true, "ticket_count" => 2, "admitted_count" => 2,
      "total_cents" => 3400, "lines" => [{ "name" => "Adult", "quantity" => 2 }])

    undo(seller_a, order)
    expect(response).to have_http_status(:created), response.body
    expect(response.parsed_body).to include("status" => "refunded", "refunded_cents" => 3400, "replayed" => false)

    order.reload
    expect(order.tickets).to all(be_cancelled)
    expect(adult.reload.quantity_sold).to eq(0)
    refund = order.refunds.sole
    expect(refund).to have_attributes(provider: "door_cash", status: "succeeded", amount_cents: 3400,
      reason: Commerce::BoxOfficeSaleVoid::REASON, requested_by_id: seller_a.id)
    expect(refund.provider_payload).to include("manual_record" => true)
    expect(ReconciliationException.where(order: order)).to be_empty
    expect(TicketInventoryRetention.where(ticket_id: order.tickets.select(:id))).to be_empty

    reversals = AdmissionAction.where(ticket_id: order.tickets.select(:id), kind: :reverse, result: :accepted)
    expect(reversals.count).to eq(2)
    expect(reversals.pluck(:reason_code)).to all(eq("box_office_sale_voided"))
    expect(AuditLog.where(action: "ticket.check_in_reversed", actor_user: seller_a).count).to eq(2)
    expect(AuditLog.where(action: "box_office.cash_sale_voided", auditable: order, actor_user: seller_a).count).to eq(1)

    counts = Admissions::Counts.call(event: event)
    expect(counts).to include(admitted: 0, currently_inside: 0)

    drawer = Commerce::DrawerReport.call(event: event)
    expect(drawer[:totals]).to include(cash_gross_cents: 3400, cash_refunded_cents: 3400, cash_cents: 0,
      cash_proceeds_cents: 0, tickets_count: 0)
    expect(Settlements::Calculator.call(event).attributes).to include(organizer_proceeds_cents: 0, payable_cents: 0)
    expect(EmailService).not_to have_received(:send_refund_notification_async)

    # A double tap replays and says the cash was already returned, by whom and when.
    undo(seller_a, order)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to include("replayed" => true, "returned_cents" => 3400, "recorded_by" => "Ana Cruz",
      "timezone" => event.event_time_zone.tzinfo.name)
    expect(Time.zone.parse(response.parsed_body.fetch("recorded_at"))).to be_within(1.minute).of(Time.current)
    expect(order.refunds.count).to eq(1)

    # A cashier whose response was lost can check that sale's state.
    get undo_path, params: { order_id: order.id }, headers: org_headers(seller_a)
    sale = response.parsed_body.fetch("sale")
    expect(sale).to include("order_id" => order.id, "can_undo" => false, "status" => "refunded")
    expect(sale.fetch("void")).to include("returned_cents" => 3400, "recorded_by" => "Ana Cruz")
  end

  [4500, 0].each do |price|
    it "refuses undo for a #{price.zero? ? 'free' : 'paid'} pass admitted on tonight's included night" do
      tonight = create(:event, :published, organizer_profile: profile, organization: organization,
        starts_at: 1.hour.ago, ends_at: 4.hours.from_now)
      tomorrow = create(:event, :published, organizer_profile: profile, organization: organization,
        starts_at: 1.day.from_now)
      pass = create(:ticket_type, event: event, name: "Two-night pass", is_pass: true, price_cents: price)
      [tonight, tomorrow].each_with_index do |night, index|
        pass.ticket_type_included_events.create!(included_event: night, position: index)
      end
      create(:event_staff_assignment, event: tonight, user: seller_a, role: :box_office)

      order = sell(seller_a, [{ ticket_type_id: pass.id, quantity: 1 }])
      expect(order.tickets.find_by!(event: tonight)).to be_checked_in
      expect(order.tickets.find_by!(event: tomorrow)).to be_issued
      order_before = order.attributes
      tickets_before = order.tickets.order(:id).map(&:attributes)
      actions = AdmissionAction.where(ticket_id: order.tickets.select(:id))
      actions_before = actions.order(:id).map(&:attributes)
      payments_before = order.payments.order(:id).map(&:attributes)
      expect(actions_before.size).to eq(1)
      reason = "Pass sales can't be undone here. Ask an Owner or Finance user to refund."

      get undo_path, headers: org_headers(seller_a)
      expect(response.parsed_body.fetch("sale")).to include("can_undo" => false, "unavailable_reason" => reason)
      undo(seller_a, order)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("error")).to eq(reason)

      expect(order.reload.attributes).to eq(order_before)
      expect(order.tickets.order(:id).map(&:attributes)).to eq(tickets_before)
      expect(order.payments.order(:id).map(&:attributes)).to eq(payments_before)
      expect(actions.order(:id).map(&:attributes)).to eq(actions_before)
      expect(pass.reload.quantity_sold).to eq(1)
      expect(order.refunds).to be_empty
      expect(AuditLog.where(action: "box_office.cash_sale_voided", auditable: order)).to be_empty
    end
  end

  it "undoes a regular ticket issued for later waiver verification" do
    create(:event_waiver, event: event, required: true, active: true)

    order = sell(seller_a, [{ ticket_type_id: adult.id, quantity: 1 }], admit_now: false)
    ticket = order.tickets.sole
    expect(ticket).to be_issued
    expect(Waivers::TicketStatus.for(ticket)).to have_attributes(waiver_required?: true, waiver_signed?: false)

    get undo_path, headers: org_headers(seller_a)
    expect(response.parsed_body.fetch("sale")).to include("can_undo" => true)
    undo(seller_a, order)
    expect(response).to have_http_status(:created), response.body
    expect(order.reload).to be_refunded
    expect(ticket.reload).to be_cancelled
    expect(adult.reload.quantity_sold).to eq(0)
    expect(AdmissionAction.where(ticket: ticket)).to be_empty
  end

  it "does not offer the undo once a ticket from the sale was scanned again" do
    order = sell(seller_a, [{ ticket_type_id: adult.id, quantity: 1 }])
    ticket = order.tickets.sole
    device = Admissions::DeviceRegistrar.call(event: event, user: scanner_user, identifier: "gate-offer", name: "Gate")
    manifest = Admissions::ManifestBuilder.call(event: event, actor: scanner_user)
    Admissions::Reconciler.call(device: device, actor: scanner_user, actions: [{
      action_uuid: SecureRandom.uuid, sequence: 1, kind: "admit", source: "online", ticket_id: ticket.id,
      credential_hash: Digest::SHA256.hexdigest(ticket.scan_credential), manifest_version: manifest.version,
      occurred_at: Time.current.iso8601
    }])

    get undo_path, headers: org_headers(seller_a)
    expect(response.parsed_body.fetch("sale")).to include("can_undo" => false,
      "unavailable_reason" => a_string_matching(/scanned since.*Owner or Finance/))
  end

  it "refuses once the seller's shift on this event has ended" do
    order = sell(seller_a, [{ ticket_type_id: adult.id, quantity: 1 }])
    EventStaffAssignment.find_by!(event: event, user: seller_a).update!(expires_at: 1.second.ago)

    expect {
      Commerce::BoxOfficeSaleVoid.call(event: event, user: seller_a, order_id: order.id)
    }.to raise_error(Commerce::BoxOfficeSaleVoid::Refused, /access for this event has ended/)
    expect(order.reload).to be_completed
    expect(order.refunds).to be_empty
  end

  it "refuses once the seller's assignment changed after the sale, even to a role that can still sell" do
    order = sell(seller_a, [{ ticket_type_id: adult.id, quantity: 1 }])
    EventStaffAssignment.find_by!(event: event, user: seller_a).update!(role: :manager)
    expect(OrganizationAuthorization.allowed?(user: seller_a, organization: organization, permission: :box_office,
      event: event)).to be(true)

    get undo_path, headers: org_headers(seller_a)
    expect(response.parsed_body.fetch("sale")).to include("can_undo" => false,
      "unavailable_reason" => a_string_matching(/assignment changed/))
    undo(seller_a, order)
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body.fetch("error")).to match(/assignment changed after this sale/)
    expect(order.reload).to be_completed
  end

  it "keeps the own-sale rule for an owner without an event assignment" do
    order = sell(owner, [{ ticket_type_id: adult.id, quantity: 1 }])
    undo(owner, order)
    expect(response).to have_http_status(:created), response.body
  end

  it "treats the most recently completed sale as the latest" do
    first = sell(seller_a, [{ ticket_type_id: adult.id, quantity: 1 }])
    second = sell(seller_a, [{ ticket_type_id: child.id, quantity: 1 }])
    # A sale completed later than a higher-numbered one (an order created
    # earlier but completed last, as offline syncs do).
    first.update_columns(completed_at: 10.seconds.from_now)
    second.update_columns(completed_at: 2.seconds.from_now)

    undo(seller_a, second)
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body.fetch("error")).to match(/most recent/)
    undo(seller_a, first)
    expect(response).to have_http_status(:created), response.body
  end

  it "recognizes offline-cash evidence without needing the column" do
    order = Order.new
    allow(order).to receive(:has_attribute?).and_call_original
    allow(order).to receive(:has_attribute?).with(:offline_cash_details).and_return(true)
    allow(order).to receive(:[]).and_call_original
    allow(order).to receive(:[]).with(:offline_cash_details).and_return({ "digest" => "offline" })
    expect(Commerce::BoxOfficeSaleVoid.offline_cash?(order)).to be(true)
    expect(Commerce::BoxOfficeSaleVoid.offline_cash?(Order.new)).to be(false)
  end

  it "refuses a sale with offline-cash evidence" do
    skip "Runs once PR #283 adds orders.offline_cash_details" unless Order.column_names.include?("offline_cash_details")

    order = sell(seller_a, [{ ticket_type_id: adult.id, quantity: 1 }])
    order.update_columns(offline_cash_details: { "digest" => "offline" })
    undo(seller_a, order)
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body.fetch("error")).to match(/recorded offline/)
  end

  it "voids a $0 under-5 sale through the free-ticket cancellation" do
    order = sell(seller_a, [{ ticket_type_id: under_five.id, quantity: 1 }])
    expect(order.total_cents).to eq(0)
    expect(order.payments).to be_empty
    expect(order.tickets.sole).to be_checked_in

    undo(seller_a, order)
    expect(response).to have_http_status(:created), response.body
    expect(order.reload).to be_cancelled
    expect(order.tickets.sole).to be_cancelled
    expect(under_five.reload.quantity_sold).to eq(0)
    expect(AuditLog.where(action: "order.free_tickets_cancelled", auditable: order).count).to eq(1)
  end

  it "voids a mixed sale with a $0 ticket and a sale sold without admission" do
    order = sell(seller_a, [{ ticket_type_id: adult.id, quantity: 1 }, { ticket_type_id: under_five.id, quantity: 1 }],
      admit_now: false)
    expect(order.tickets).to all(be_issued)

    undo(seller_a, order)
    expect(response).to have_http_status(:created), response.body
    expect(order.reload.tickets).to all(be_cancelled)
    expect([adult.reload.quantity_sold, under_five.reload.quantity_sold]).to eq([0, 0])
    expect(AdmissionAction.where(kind: :reverse)).to be_empty
  end

  it "refuses another seller's sale" do
    order = sell(seller_a, [{ ticket_type_id: adult.id, quantity: 1 }])
    undo(seller_b, order)
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body.fetch("error")).to match(/your own/)
    expect(order.reload).to be_completed
  end

  it "refuses when the seller has made a newer cash sale" do
    first = sell(seller_a, [{ ticket_type_id: adult.id, quantity: 1 }])
    sell(seller_a, [{ ticket_type_id: child.id, quantity: 1 }])
    undo(seller_a, first)
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body.fetch("error")).to match(/most recent/)
    expect(first.reload.tickets).to all(be_checked_in)
  end

  it "refuses after five minutes" do
    order = sell(seller_a, [{ ticket_type_id: adult.id, quantity: 1 }])
    order.update_columns(completed_at: 6.minutes.ago)
    get undo_path, headers: org_headers(seller_a)
    expect(response.parsed_body.fetch("sale")).to include("can_undo" => false)
    undo(seller_a, order)
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body.fetch("error")).to match(/5 minutes/)
  end

  it "refuses when a ticket was scanned again after the sale" do
    order = sell(seller_a, [{ ticket_type_id: adult.id, quantity: 1 }])
    ticket = order.tickets.sole
    device = Admissions::DeviceRegistrar.call(event: event, user: scanner_user, identifier: "gate-1", name: "Gate")
    manifest = Admissions::ManifestBuilder.call(event: event, actor: scanner_user)
    Admissions::Reconciler.call(device: device, actor: scanner_user, actions: [{
      action_uuid: SecureRandom.uuid, sequence: 1, kind: "exit", source: "online", ticket_id: ticket.id,
      credential_hash: Digest::SHA256.hexdigest(ticket.scan_credential), manifest_version: manifest.version,
      occurred_at: Time.current.iso8601
    }])
    expect(ticket.admission_actions.reload.count).to eq(2)

    undo(seller_a, order)
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body.fetch("error")).to match(/scanned since.*Owner or Finance/)
    expect(order.reload).to be_completed
    expect(order.refunds).to be_empty
  end

  it "refuses when a refund already exists" do
    order = sell(seller_a, [{ ticket_type_id: adult.id, quantity: 1 }], admit_now: false)
    Commerce::RefundCreator.call(order: order, amount_cents: 500, reason: "Partial cash return", requested_by: owner,
      idempotency_key: "partial", cash_return: { reference: "Drawer", returned_at: Time.current.utc.iso8601(6) })
    undo(seller_a, order)
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body.fetch("error")).to match(/refund/)
  end

  it "is not available to a door scanner" do
    order = sell(seller_a, [{ ticket_type_id: adult.id, quantity: 1 }])
    undo(scanner_user, order)
    expect(response).to have_http_status(:forbidden)
  end

  it "keeps the normal refund flow from reusing the void exemption on a used ticket" do
    order = sell(seller_a, [{ ticket_type_id: adult.id, quantity: 1 }])
    ticket = order.tickets.sole
    expect(ticket.admission_voided_with_sale?).to be(false)
    refund = Commerce::RefundCreator.call(order: order, reason: Commerce::BoxOfficeSaleVoid::REASON, requested_by: owner,
      idempotency_key: "manager-full", organizer_initiated: true,
      cash_return: { reference: "Drawer", returned_at: Time.current.utc.iso8601(6) })
    expect(refund).to be_succeeded
    # An admitted ticket refunded without the void keeps its inventory for review.
    expect(ticket.reload.inventory_retained?).to be(true)
    expect(adult.reload.quantity_sold).to eq(1)
  end
end

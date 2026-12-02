# frozen_string_literal: true

require "rails_helper"

# Edge cases for EventNightSummary: where money really is, the statement's
# own reconciliation, channel and validity classification, pass and
# lead-override check-ins, and undo classification.
RSpec.describe EventNightSummary, type: :request do
  let(:profile) { create(:organizer_profile, :verified) }
  let(:organization) { profile.organization }
  let(:owner) { profile.user }
  let(:event) do
    create(:event, :published, organizer_profile: profile, organization: organization,
      starts_at: 1.hour.ago, ends_at: 5.hours.from_now, re_entry_mode: "exit_scan", box_office_locations: ["Door"])
  end
  let!(:adult) { create(:ticket_type, event: event, name: "Adult", price_cents: 1700, quantity_available: 100) }
  let(:seller) { create(:user, first_name: "Ana", last_name: "Cruz") }

  def summary(target = event)
    described_class.call(event: target, amounts: true, counts: true)
  end

  def cash_sale(target, items, admit_now: true)
    Commerce::CashSaleCreator.call(event: target, user: seller,
      parameters: { line_items: items, payment_method: "door_cash", admit_now: admit_now, sales_location: "Door" },
      idempotency_key: "case-#{SecureRandom.hex(6)}").order
  end

  def cash_return(order, amount, reason:, key: SecureRandom.hex(4))
    Commerce::RefundCreator.call(order: order, amount_cents: amount, reason: reason, requested_by: owner,
      idempotency_key: key, organizer_initiated: true,
      cash_return: { reference: "Door drawer", returned_at: Time.current.utc.iso8601(6) })
  end

  before do
    allow(EmailService).to receive(:send_order_confirmation_async)
    allow(EmailService).to receive(:send_refund_notification_async)
    allow(StripeService).to receive(:refund_payment).and_raise("No provider refunds in this spec")
    create(:organization_membership, organization: organization, user: seller, role: :box_office)
    create(:event_staff_assignment, event: event, user: seller, role: :box_office)
  end

  it "shows a $17 sale on the organizer's own card terminal as already with the organizer" do
    order, = record_card_sale!(event, ticket_type: adult, quantity: 1, buyer_fee_cents: 0, processing_fee_cents: 0)
    order.update_columns(source: "box_office", payment_method: "door_card", sold_by_id: seller.id, sales_location: "Door")

    data = summary
    statement = PayoutStatement.call(event: event)
    expect(data[:payout]).to include(organizer_terminal_cents: 1700, hafapass_holds_cents: 0, door_cash_cents: 0,
      net_proceeds_cents: statement[:totals][:net_proceeds_cents],
      still_to_come_label: statement[:closing][:total_label], still_to_come_cents: statement[:closing][:total_cents])
    expect(described_class::PAYOUT_LABELS.fetch(:organizer_terminal_cents)).to include("already with you")
  end

  it "counts online card money as held by HåfaPass until it is sent" do
    record_card_sale!(event, ticket_type: adult, quantity: 1, buyer_fee_cents: 0, processing_fee_cents: 0)
    expect(summary[:payout]).to include(organizer_terminal_cents: 0, hafapass_holds_cents: 1700)
  end

  it "does not call the night reconciled when the payout statement finds a contradiction" do
    record_card_sale!(event, ticket_type: adult, quantity: 1, processing_fee_cents: 0)
    allow_any_instance_of(PayoutStatement).to receive(:notes)
      .and_return(["Chargebacks or refunds after your payout mean you owe $1.00."])

    data = summary
    expect(data[:reconciliation][:payout_statement]).to include(matches: false, contradictions: ["owe_note_mismatch"])
    expect(data[:reconciles]).to be(false)
  end

  it "puts free online orders in their own channel" do
    free = create(:ticket_type, event: event, name: "Community free", price_cents: 0, quantity_available: 50)
    order = Commerce::OrderCreator.call(event: event, user: nil, buyer_name: "Free Buyer", buyer_email: "free@example.com",
      payment_required: false, line_items: [{ ticket_type_id: free.id, quantity: 2 }]).order
    expect(order).to be_completed

    channels = summary[:channels].index_by { |row| row[:key] }
    expect(channels["online_free"]).to include(orders_count: 1, tickets_count: 2, gross_cents: 0)
    expect(channels["online"]).to include(orders_count: 0, tickets_count: 0)
  end

  it "does not count a refunded ticket kept after admission as valid" do
    kept = cash_sale(event, [{ ticket_type_id: adult.id, quantity: 1 }])
    cash_return(kept, 1700, reason: "Customer left early")
    expect(kept.tickets.reload.sole.inventory_retained?).to be(true)
    cash_sale(event, [{ ticket_type_id: adult.id, quantity: 1 }])

    expect(summary[:ticket_types].find { |row| row[:name] == "Adult" }).to include(sold_count: 2, active_count: 1)
  end

  it "counts a pass event's admissions on its included nights" do
    night = event
    pass_event = create(:event, :published, organizer_profile: profile, organization: organization,
      title: "Weekend pass", starts_at: 1.hour.ago, ends_at: 1.day.from_now, box_office_locations: ["Door"])
    create(:event_staff_assignment, event: pass_event, user: seller, role: :box_office)
    pass = create(:ticket_type, event: pass_event, name: "2-day pass", price_cents: 3000, quantity_available: 20, is_pass: true)
    pass.ticket_type_included_events.create!(included_event: night, position: 0)
    order = cash_sale(pass_event, [{ ticket_type_id: pass.id, quantity: 1 }], admit_now: false)
    child = order.tickets.find_by!(event_id: night.id)

    scanner = create(:user)
    create(:organization_membership, organization: organization, user: scanner, role: :scanner)
    create(:event_staff_assignment, event: night, user: scanner, role: :scanner)
    device = Admissions::DeviceRegistrar.call(event: night, user: scanner, identifier: "pass-gate", name: "Gate")
    manifest = Admissions::ManifestBuilder.call(event: night, actor: scanner)
    result = Admissions::Reconciler.call(device: device, actor: scanner, actions: [{
      action_uuid: SecureRandom.uuid, sequence: 1, kind: "admit", source: "online", ticket_id: child.id,
      credential_hash: Digest::SHA256.hexdigest(child.scan_credential), manifest_version: manifest.version,
      occurred_at: Time.current.iso8601
    }]).sole
    expect(result.action).to be_result_accepted

    expect(summary(pass_event)[:check_ins]).to include(admitted_count: 1, door_sold_admitted_count: 1)
    expect(summary(night)[:check_ins]).to include(admitted_count: 1, door_sold_admitted_count: 1)
  end

  it "counts a scanner lead's admitting override as a first admission, once" do
    order = cash_sale(event, [{ ticket_type_id: adult.id, quantity: 1 }], admit_now: false)
    ticket = order.tickets.sole
    ticket.check_in!(occurred_at: Time.current)
    AdmissionAction.create!(organization: organization, event: event, ticket: ticket, actor_user: owner,
      action_uuid: SecureRandom.uuid, kind: :override, source: :manual, result: :accepted,
      reason_code: "lead_override_admitted", occurred_at: Time.current, received_at: Time.current,
      occupancy_day: event.occupancy_day_for(Time.current), metadata: { override_action: "admit" })
    AdmissionAction.create!(organization: organization, event: event, ticket: ticket, actor_user: owner,
      action_uuid: SecureRandom.uuid, kind: :override, source: :manual, result: :accepted,
      reason_code: "lead_override_cleared", occurred_at: Time.current, received_at: Time.current,
      occupancy_day: event.occupancy_day_for(Time.current), metadata: { override_action: "clear" })

    expect(summary[:check_ins]).to include(admitted_count: 1, door_sold_admitted_count: 1)
  end

  it "classifies undone sales from the void audit, not from a refund's reason text" do
    undone = cash_sale(event, [{ ticket_type_id: adult.id, quantity: 1 }])
    Commerce::BoxOfficeSaleVoid.call(event: event, user: seller, order_id: undone.id)
    other = cash_sale(event, [{ ticket_type_id: adult.id, quantity: 1 }], admit_now: false)
    # A manager typing the same reason text on an ordinary $5 refund.
    cash_return(other, 500, reason: Commerce::BoxOfficeSaleVoid::REASON)

    expect(summary[:refunds]).to eq(refunds_count: 1, refunded_cents: 500, voids_count: 1, voided_cents: 1700)
  end
end

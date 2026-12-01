require "rails_helper"

RSpec.describe Commerce::CashSaleCreator do
  let(:event) { create(:event, :published, starts_at: 3.days.from_now) }
  let(:user) { event.organizer_profile.user }
  let(:ticket_type) { create(:ticket_type, event: event, price_cents: 500, quantity_available: 10) }
  let(:parameters) { { line_items: [{ ticket_type_id: ticket_type.id, quantity: 1 }], payment_method: "door_cash" } }

  def sell(**overrides)
    described_class.call(event: event, user: user, parameters: parameters, idempotency_key: "cash-receipt", **overrides)
  end

  before { allow(EmailService).to receive(:send_order_confirmation_async) }

  it "binds a cash receipt to the initiating user" do
    sell
    expect { sell(user: create(:user)) }.to raise_error(described_class::Conflict)
    expect(Order.count).to eq(1)
    expect(ticket_type.reload.quantity_sold).to eq(1)
  end

  it "does not expose another organization's receipt" do
    sell
    other_event = create(:event, :published, starts_at: 3.days.from_now)
    other_type = create(:ticket_type, event: other_event)
    expect {
      sell(event: other_event, user: other_event.organizer_profile.user,
        parameters: { line_items: [{ ticket_type_id: other_type.id, quantity: 1 }], payment_method: "door_cash" })
    }.to raise_error(described_class::Conflict)
    expect(Order.count).to eq(1)
  end

  it "canonicalizes object key order without changing the requested inventory" do
    first = sell
    retry_parameters = { "payment_method" => "door_cash", "line_items" => [{ "quantity" => 1, "ticket_type_id" => ticket_type.id }] }
    expect(sell(parameters: retry_parameters).order.id).to eq(first.order.id)
    expect(Order.count).to eq(1)
  end

  it "rolls back the receipt, inventory and payment together when completion fails" do
    allow(Commerce::OrderLifecycle).to receive(:complete!).and_raise("completion interrupted")
    expect { sell }.to raise_error("completion interrupted")
    expect(Order.count).to eq(0)
    expect(Payment.count).to eq(0)
    expect(OrderItem.count).to eq(0)
    expect(InventoryHold.count).to eq(0)
    expect(ticket_type.reload.quantity_sold).to eq(0)

    allow(Commerce::OrderLifecycle).to receive(:complete!).and_call_original
    expect(sell.order).to be_completed
    expect(Order.count).to eq(1)
    expect(ticket_type.reload.quantity_sold).to eq(1)
  end

  it "audits a completed cash sale once across receipt retries, identifying the actual cashier" do
    allow(AuditLogger).to receive(:record!).and_call_original
    result = sell
    expect(sell.order.id).to eq(result.order.id)
    entries = AuditLog.where(action: "box_office.cash_sale_created", auditable: result.order)
    expect(entries.count).to eq(1)
    expect(entries.sole.actor_user).to eq(user)
    expect(entries.sole.after_data).to include("status" => "completed", "total_cents" => 500,
      "payment_method" => "door_cash")
    expect(entries.sole.attributes.to_json).not_to include(result.order.buyer_email, result.order.buyer_name)
    expect(AuditLogger).to have_received(:record!).with(hash_including(action: "box_office.cash_sale_created",
      actor: user, event: event, source: "user", deduplication_key: "cash_sale/#{result.order.id}")).once
  end

  it "completes cash, inventory, tickets and receipt when audit storage fails" do
    ticket_type
    allow(Sentry).to receive(:capture_exception)
    allow(AuditLog).to receive(:create_or_find_by!).and_call_original
    allow(AuditLog).to receive(:create_or_find_by!).with(hash_including(action: "box_office.cash_sale_created"))
      .and_raise(ActiveRecord::RecordInvalid.new(AuditLog.new))
    result = sell
    expect(result.order).to be_completed
    expect(Payment.count).to eq(1)
    expect(Ticket.count).to eq(1)
    expect(ticket_type.reload.quantity_sold).to eq(1)
    expect(AuditWriteFailure.where(action: "box_office.cash_sale_created", auditable_id: result.order.id)).to exist
    expect(Sentry).to have_received(:capture_exception).with(an_instance_of(AuditLogger::WriteError),
      extra: hash_including(action: "box_office.cash_sale_created"))
  end

  it "preserves the legacy request digest across deploy for retries with neither admit_now nor sales_location" do
    canonical = lambda do |value|
      case value
      when Hash then value.keys.sort.to_h { |name| [name, canonical.call(value[name])] }
      when Array then value.map { |entry| canonical.call(entry) }
      else value
      end
    end
    legacy_requested = {
      "line_items" => [{ "ticket_type_id" => ticket_type.id, "quantity" => 1 }],
      "payment_method" => "door_cash",
      "seat_hold_digest" => Digest::SHA256.hexdigest("")
    }
    legacy_digest = Digest::SHA256.hexdigest(JSON.generate(canonical.call(
      "event_id" => event.id,
      "organization_id" => event.organization_id,
      "user_id" => user.id,
      "request" => legacy_requested
    )))

    first = sell
    expect(first.order.cash_sale_request_digest).to eq(legacy_digest)

    # Simulate a pre-deploy saved order with the legacy digest and retry unchanged
    first.order.update_column(:cash_sale_request_digest, legacy_digest)
    replayed = sell
    expect(replayed.replayed).to be(true)
    expect(replayed.order.id).to eq(first.order.id)

    # Changing sales_location or admit_now on the same key still conflicts (409)
    expect {
      sell(parameters: parameters.merge(sales_location: "Door"))
    }.to raise_error(described_class::Conflict)
    expect {
      sell(parameters: parameters.merge(admit_now: true))
    }.to raise_error(described_class::Conflict)
  end

  it "replays an existing cash sale before new-sale location and admission-window validations" do
    event.update!(
      doors_open_at: 2.hours.ago,
      starts_at: 1.hour.ago,
      ends_at: 4.hours.from_now,
      box_office_locations: [{ "name" => "Door", "admits_at_door" => true }]
    )
    admit_params = parameters.merge(sales_location: "Door", admit_now: true)
    first = sell(parameters: admit_params)
    expect(first.replayed).to be(false)

    # Remove the original location and close the admission window after the sale succeeded
    event.update!(
      doors_open_at: 8.hours.ago,
      starts_at: 7.hours.ago,
      ends_at: 1.hour.ago,
      box_office_locations: [{ "name" => "Deal Depot", "admits_at_door" => false }]
    )

    replayed = sell(parameters: admit_params)
    expect(replayed.replayed).to be(true)
    expect(replayed.order.id).to eq(first.order.id)
  end
end

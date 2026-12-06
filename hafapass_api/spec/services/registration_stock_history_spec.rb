# frozen_string_literal: true

require "rails_helper"

RSpec.describe RegistrationStockHistory, webmock: true do
  let(:event) { create(:event, :published, doors_open_at: nil, created_at: 3.days.ago) }
  let(:cutoff) { 1.hour.ago }

  before do
    allow(RegistrationClassification).to receive(:drained_at).and_return(cutoff)
    allow(EmailService).to receive(:send_order_confirmation_async)
  end

  it "backfills a historical seat hold after its reservation rows are gone" do
    configuration = create(:event_seating_configuration)
    seat = create(:event_seat, event_seating_configuration: configuration)
    seating_event = configuration.event
    history = Seating::Audit.record!(event: seating_event, action: "seat_hold.created",
      metadata: { event_seat_ids: [seat.id] })
    expect(seat.seat_holds).to be_empty
    expect(AuditLog.where(event: seating_event, action: history.action)).not_to exist

    2.times { described_class.backfill!(after_event_id: seating_event.id - 1, limit: 1) }
    expect(seating_event.reload.first_stock_reserved_at).to eq(history.occurred_at)
    expect(seat.ticket_type.reload.first_stock_reserved_at).to eq(history.occurred_at)
    expect { described_class.record_unused!(event_id: seating_event.id, evidence: "review/seat") }
      .to raise_error(ArgumentError, "Stock history already exists")
  end

  it "uses the surviving offered waitlist audit for a departed reservation" do
    type = create(:ticket_type, event: event)
    offer = create(:waitlist_offer, ticket_type: type, event: event,
      waitlist_entry: create(:waitlist_entry, event: event, ticket_type: type))
    audit = AuditLog.find_by!(auditable: offer, action: "waitlist_offer.created")
    offer.delete

    expect(described_class.historical_reservation_at(event)).to eq(audit.occurred_at)
    expect(described_class.historical_reservation_at(type)).to eq(audit.occurred_at)
  end

  describe "history on an included pass night" do
    let(:seller) { create(:event, organizer_profile: event.organizer_profile) }
    let(:pass_type) { create(:ticket_type, event: seller) }

    before { pass_type.ticket_type_included_events.create!(included_event: event) }

    it "uses a parent type stamp even when the night is backfilled before the selling event" do
      at = 2.days.ago.change(usec: 0)
      pass_type.update_columns(first_stock_reserved_at: at)
      expect(seller.id).to be > event.id
      expect(seller.first_stock_reserved_at).to be_nil

      expect(described_class.historical_reservation_at(event)).to eq(at)
      2.times { described_class.backfill!(after_event_id: event.id - 1, limit: 1) }
      expect(event.reload.first_stock_reserved_at).to eq(at)
      expect(seller.reload.first_stock_reserved_at).to be_nil
    end

    it "uses a sold counter with no surviving parent ticket or order item" do
      pass_type.update!(quantity_sold: 1)

      expect(described_class.historical_reservation_at(event)).to eq(pass_type.reload.updated_at)
      expect { described_class.record_unused!(event_id: event.id, evidence: "review/night") }
        .to raise_error(ArgumentError, "Stock history already exists")
    end

    it "uses the selling-event audits after the allocation and offered waitlist rows are gone" do
      allocation = pass_type.inventory_allocations.create!(name: "Reserved passes", purpose: "other", quantity: 1)
      allocation_audit = AuditLog.find_by!(auditable: allocation, action: "inventory_allocation.created")
      allocation.delete
      expect(described_class.historical_reservation_at(event)).to eq(allocation_audit.occurred_at)

      other_night = create(:event, organizer_profile: event.organizer_profile)
      other_pass = create(:ticket_type, event: seller)
      other_pass.ticket_type_included_events.create!(included_event: other_night)
      offer = create(:waitlist_offer, waitlist_entry: create(:waitlist_entry, event: seller, ticket_type: other_pass))
      offer_audit = AuditLog.find_by!(auditable: offer, action: "waitlist_offer.created")
      offer.delete

      expect(described_class.historical_reservation_at(other_night)).to eq(offer_audit.occurred_at)
      expect { described_class.record_unused!(event_id: other_night.id, evidence: "review/night") }
        .to raise_error(ArgumentError, "Stock history already exists")
      described_class.backfill!(after_event_id: event.id - 1, limit: 3)
      expect(event.reload.first_stock_reserved_at).to eq(allocation_audit.occurred_at)
      expect(other_night.reload.first_stock_reserved_at).to eq(offer_audit.occurred_at)
      expect(other_pass.reload.first_stock_reserved_at).to eq(offer_audit.occurred_at)
    end

    it "ignores unrelated seller stock, audits scoped to a different event, and non-offered waitlist audits" do
      other_type = create(:ticket_type, event: seller, quantity_sold: 1)
      unrelated = create(:event, organizer_profile: event.organizer_profile)
      unrelated_pass = create(:ticket_type, event: unrelated)
      unrelated_pass.ticket_type_included_events.create!(included_event: event)
      AuditLogger.record!(action: "inventory_allocation.created", auditable: other_type, event: seller,
        after_data: { ticket_type_id: other_type.id })
      AuditLogger.record!(action: "inventory_allocation.created", auditable: unrelated, event: unrelated,
        after_data: { ticket_type_id: pass_type.id })
      offer = create(:waitlist_offer, status: :expired,
        waitlist_entry: create(:waitlist_entry, event: seller, ticket_type: pass_type))
      offer.delete

      expect(described_class.historical_reservation_at(event)).to be_nil
      expect(described_class.verified_unused?(event, cutoff: cutoff)).to be(false)
    end
  end

  it "backfills a durable identity only after drain for a compatible legacy series event" do
    series = create(:event_series, organization: event.organization)
    incompatible = create(:event, organizer_profile: event.organizer_profile)
    [event, incompatible].each do |legacy|
      EventSeriesMembership.insert!({ event_id: legacy.id, event_series_id: series.id, role: :registration, position: 0 })
    end
    allow(RegistrationClassification).to receive(:drained_at).and_return(nil)
    described_class.backfill!(after_event_id: event.id - 1, limit: 2)
    expect(event.reload.external_id).to be_nil

    allow(RegistrationClassification).to receive(:drained_at).and_return(cutoff)
    described_class.backfill!(after_event_id: event.id - 1, limit: 2)
    identity = event.reload.external_id
    expect(identity).to be_present
    expect(incompatible.reload).not_to be_registration_without_door

    described_class.backfill!(after_event_id: event.id - 1, limit: 2)
    expect(event.reload.external_id).to eq(identity)
  end

  it "uses catalog holds from legacy checkout when limits were in force at reservation" do
    item = create(:catalog_item, event: event, inventory_quantity: 2)
    # Simulate an outgoing writer while exercising the actual ledger path.
    allow(described_class).to receive(:stamp!)
    order = catalog_order(item)
    hold = order.catalog_item_holds.sole
    item.update!(inventory_quantity: nil)

    expect(event.reload.first_stock_reserved_at).to be_nil
    expect(described_class.historical_reservation_at(event)).to eq(hold.created_at)
    expect { described_class.record_unused!(event_id: event.id, evidence: "review/catalog") }
      .to raise_error(ArgumentError, "Stock history already exists")
  end

  it "requires review on a legacy unlimited donation but accepts proof after order completion and expiry audits" do
    item = create(:catalog_item, :donation, event: event)
    order = catalog_order(item, amount_cents: 500)
    expect(order).to be_completed
    expect(order.catalog_item_holds.sole).to be_consumed
    item.update!(inventory_quantity: 10)
    expired = create(:order, :pending, event: event, status: :expired)
    AuditLogger.record!(action: "order.expired", auditable: expired, event: event)

    expect(AuditLog.where(event: event).pluck(:action)).to include("order.completed", "order.expired")
    expect(event.reload.first_stock_reserved_at).to be_nil
    expect(described_class.historical_reservation_at(event)).to be_nil
    expect(described_class.verified_unused?(event, cutoff: cutoff)).to be(false)
    described_class.record_unused!(event_id: event.id, evidence: "review/donation")
    expect(described_class.verified_unused?(event, cutoff: cutoff)).to be(true)
  end

  it "stamps limited donations with the same rule as limited merchandise" do
    order = catalog_order(create(:catalog_item, :donation, event: event, inventory_quantity: 3), amount_cents: 500)

    expect(order).to be_completed
    expect(event.reload.first_stock_reserved_at).to be_present
  end

  it "replays an existing checkout without reserving stock twice after the edit switch is off" do
    type = create(:ticket_type, :free, event: event, quantity_available: 1)
    params = { event: event, line_items: [{ ticket_type_id: type.id, quantity: 1 }],
      buyer_email: "buyer@example.invalid", buyer_name: "Sample Buyer", payment_required: false,
      checkout_key_digest: "a" * 64, checkout_request_digest: "b" * 64 }
    first = Commerce::OrderCreator.call(**params).order
    stamp = event.reload.first_stock_reserved_at
    allow(RegistrationClassification).to receive(:enabled?).and_return(false)

    expect(Commerce::OrderCreator.call(**params).order).to eq(first)
    expect(event.reload.first_stock_reserved_at).to eq(stamp)
    expect(type.reload.quantity_sold).to eq(1)
    expect(first.inventory_holds.count).to eq(1)
  end

  def catalog_order(item, **selection)
    Commerce::OrderCreator.call(event: event, line_items: [],
      catalog_items: [{ catalog_item_id: item.id, quantity: 1, **selection }],
      buyer_email: "buyer@example.invalid", buyer_name: "Sample Buyer", payment_required: false).order
  end
end

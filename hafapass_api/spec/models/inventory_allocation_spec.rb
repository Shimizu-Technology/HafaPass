# frozen_string_literal: true

require "rails_helper"

RSpec.describe InventoryAllocation do
  let(:event) do
    create(:event, :published, max_capacity: 5,
      box_office_locations: [{ name: "Door", admits_at_door: true }, { name: "Deal Depot", admits_at_door: false }])
  end
  let(:type) { create(:ticket_type, event: event, quantity_available: 10) }
  let(:hold) { type.inventory_allocations.build }
  let(:manager) { InventoryAllocationManager.new(hold) }

  it "validates purpose, quantity, and the configured box office location" do
    hold.assign_attributes(name: "  Retail  ", quantity: 0, purpose: "retail", sales_location: "Unknown")
    expect(hold).not_to be_valid
    expect(hold.errors.attribute_names).to contain_exactly(:purpose, :quantity, :sales_location)

    manager.save!(name: "  Retail  ", quantity: 2, purpose: "box_office", sales_location: "deal depot")
    expect(hold).to have_attributes(name: "Retail", sales_location: "Deal Depot", remaining_quantity: 2)
  end

  it "accounts for holds in event and ticket-type inventory and enforces capacity on increases" do
    manager.save!(name: "Sponsors", quantity: 3, purpose: "sponsor")
    expect(type.available_quantity).to eq(7)
    expect(EventCapacity.remaining_for(event)).to eq(2)
    expect(EventCapacity.remaining_for_events([event])).to eq(event.id => 2)
    expect { manager.save!(quantity: 6) }.to raise_error(InventoryAllocationManager::Invalid)
    expect(hold.reload.quantity).to eq(3)

    manager.release!(quantity: 1)
    expect(hold.reload).to have_attributes(released_quantity: 1, remaining_quantity: 2)
    expect(EventCapacity.remaining_for(event)).to eq(3)
    expect(type.available_quantity).to eq(8)
  end

  it "reserves a spot in every included night and blocks an increase beyond the tightest night" do
    night = create(:event, :published, organization: event.organization, organizer_profile: event.organizer_profile, max_capacity: 2)
    TicketTypeIncludedEvent.create!(ticket_type: type, included_event: night, position: 0)
    night_type = create(:ticket_type, event: night, quantity_available: 2)
    expect { manager.save!(name: "Team", quantity: 3, purpose: "team") }.to raise_error(InventoryAllocationManager::Invalid)
    manager.save!(name: "Team", quantity: 2, purpose: "team")
    expect(EventCapacity.remaining_for_events([event, night])).to eq(event.id => 3, night.id => 0)
    expect do
      Commerce::OrderCreator.call(event: night, line_items: [{ ticket_type_id: night_type.id, quantity: 1 }],
        buyer_name: "Buyer", buyer_email: "buyer@example.invalid", complimentary: true)
    end.to raise_error(Commerce::OrderCreator::CheckoutError, /event capacity/)
    manager.release!
    expect(EventCapacity.remaining_for(night)).to eq(2)
  end

  it "returns a pending card draw to the hold when the checkout expires" do
    manager.save!(name: "Retail", quantity: 4, purpose: "box_office", sales_location: "Deal Depot")
    allow(LaunchCapabilities).to receive(:enabled?).and_call_original
    allow(LaunchCapabilities).to receive(:enabled?).with(:door_card).and_return(true)
    result = Commerce::OrderCreator.call(event: event, line_items: [{ ticket_type_id: type.id, quantity: 2 }],
      buyer_name: "Retail Buyer", buyer_email: "retail@example.invalid", payment_required: true,
      payment_provider: "clover", payment_method: "door_card", source: "box_office", sales_location: "Deal Depot")

    expect(result.order).to be_pending
    expect(hold.reload).to have_attributes(remaining_quantity: 2, issued_quantity: 0)
    expect(type.available_quantity).to eq(6)
    expect(EventCapacity.remaining_for(event)).to eq(1)

    result.order.inventory_holds.update_all(expires_at: 1.second.ago)
    expect(hold.reload.remaining_quantity).to eq(4)
    expect(type.available_quantity).to eq(6)
    expect(EventCapacity.remaining_for(event)).to eq(1)
  end

  it "applies the existing door cap and only credits the matching retail location" do
    type.update!(door_allocation: 2)
    manager.save!(name: "Retail", quantity: 5, purpose: "box_office", sales_location: "Deal Depot")
    sell = lambda do |location, quantity|
      Commerce::OrderCreator.call(event: event, source: "box_office", sales_location: location,
        line_items: [{ ticket_type_id: type.id, quantity: quantity }],
        buyer_name: "Retail Buyer", buyer_email: "retail@example.invalid", payment_required: false,
        service_fee: false, payment_method: "door_cash")
    end
    expect { sell.call("Door", 1) }.to raise_error(Commerce::OrderCreator::CheckoutError, /event capacity/)
    expect { sell.call("Deal Depot", 3) }.to raise_error(Commerce::OrderCreator::CheckoutError, /Only 2 door tickets/)
    expect(sell.call("Deal Depot", 2).order).to be_completed
    expect(hold.reload).to have_attributes(issued_quantity: 2, remaining_quantity: 3)
    expect(EventCapacity.remaining_for(event)).to eq(0)
  end

  it "denies a waitlist offer when a named hold reserves the last pass-night capacity" do
    night = create(:event, :published, organization: event.organization, organizer_profile: event.organizer_profile, max_capacity: 2)
    TicketTypeIncludedEvent.create!(ticket_type: type, included_event: night, position: 0)
    manager.save!(name: "Team", quantity: 2, purpose: "team")
    allow(WaitlistDelivery).to receive(:ensure_address!)
    entry = create(:waitlist_entry, event: event, ticket_type: type, quantity: 1)

    expect { WaitlistOffers::Issuer.call(entry: entry) }.to raise_error(WaitlistOffers::Issuer::OfferError, /No inventory/)
    manager.release!(quantity: 1)
    expect(WaitlistOffers::Issuer.call(entry: entry).quantity).to eq(1)
    expect(EventCapacity.remaining_for(night)).to eq(0)
  end
end

# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Correction migrations (p1.17c)" do
  it "has the corrected_quantity column on inventory_allocations" do
    expect(InventoryAllocation.column_names).to include("corrected_quantity")
    expect(InventoryAllocation.columns_hash["corrected_quantity"].default).to eq("0")
    expect(InventoryAllocation.columns_hash["corrected_quantity"].null).to be false
  end

  it "has the sponsor_comp_corrections table with correct columns" do
    expect(SponsorCompCorrection.table_name).to eq("sponsor_comp_corrections")
    expected = %w[id sponsor_package_id inventory_allocation_id old_ticket_id replacement_ticket_id
      actor_id request_key_digest request_digest old_face_value_cents replacement_face_value_cents
      created_at updated_at]
    expect(SponsorCompCorrection.column_names).to match_array(expected)
  end

  it "enforces nonnegative corrected_quantity" do
    event = create(:event, :published)
    type = create(:ticket_type, event: event, quantity_available: 10)
    allocation = type.inventory_allocations.build
    InventoryAllocationManager.new(allocation).save!(name: "Test", purpose: "sponsor", quantity: 4)
    expect {
      allocation.update_column(:corrected_quantity, -1)
    }.to raise_error(ActiveRecord::StatementInvalid, /inventory_allocations_corrected_quantity_nonnegative/)
  end

  it "has a partial index on allocation-backed cancelled tickets" do
    index = ActiveRecord::Base.connection.indexes("tickets").find { |idx|
      idx.name == "index_tickets_allocation_cancellation_reason"
    }
    expect(index).to be_present
    expect(index.columns).to eq(["inventory_allocation_id", "cancellation_reason"])
  end
end

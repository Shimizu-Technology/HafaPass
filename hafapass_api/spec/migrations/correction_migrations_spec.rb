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

  it "has validated foreign keys on sponsor_comp_corrections" do
    fks = ActiveRecord::Base.connection.foreign_keys("sponsor_comp_corrections")
    expect(fks.map(&:to_table)).to include("sponsor_packages", "inventory_allocations", "tickets", "users")
    expect(fks.select { |fk| fk.to_table == "tickets" }.size).to eq(2)
    fks.each { |fk| expect(fk.options[:validate]).not_to eq(false), "FK to #{fk.to_table} (#{fk.column}) should be validated" }
  end

  it "has the unique indexes on sponsor_comp_corrections" do
    indexes = ActiveRecord::Base.connection.indexes("sponsor_comp_corrections")
    old_ticket = indexes.find { |idx| idx.name == "index_sponsor_comp_corrections_unique_old_ticket" }
    package_key = indexes.find { |idx| idx.name == "index_sponsor_comp_corrections_unique_package_key" }
    expect(old_ticket).to be_present
    expect(old_ticket.unique).to be true
    expect(package_key).to be_present
    expect(package_key.unique).to be true
  end

  describe "down/up round-trip" do
    self.use_transactional_tests = false

    it "migrates down then up and 050540 validates all deferred constraints" do
      connection = ActiveRecord::Base.connection
      context = ActiveRecord::MigrationContext.new(Rails.root.join("db/migrate"))

      begin
        context.run(:down, 20261204050540)

        expect(context.get_all_versions).not_to include(20261204050540)
        fks_after_down = connection.foreign_keys("sponsor_comp_corrections")
        expect(fks_after_down.size).to eq(5)
        expect(fks_after_down).to all(satisfy { |fk| fk.options[:validate] != false })
        check_after_down = connection.check_constraints("inventory_allocations")
          .find { |c| c.name == "inventory_allocations_corrected_quantity_nonnegative" }
        expect(check_after_down).to be_present
        expect(check_after_down.validated?).to be true

        context.run(:down, 20261204050520)
        context.run(:down, 20261204050500)

        expect(connection.column_exists?(:inventory_allocations, :corrected_quantity)).to be false
        expect(connection.table_exists?(:sponsor_comp_corrections)).to be false
        expect(connection.indexes("tickets").none? { |idx| idx.name == "index_tickets_allocation_cancellation_reason" }).to be true

        context.run(:up, 20261204050500)

        expect(connection.column_exists?(:inventory_allocations, :corrected_quantity)).to be true
        expect(connection.table_exists?(:sponsor_comp_corrections)).to be true
        unvalidated_fks = connection.foreign_keys("sponsor_comp_corrections").select { |fk| fk.options[:validate] == false }
        expect(unvalidated_fks.size).to eq(5)
        check = connection.check_constraints("inventory_allocations").find { |c| c.name == "inventory_allocations_corrected_quantity_nonnegative" }
        expect(check).to be_present
        expect(check.validated?).to be false

        context.run(:up, 20261204050520)

        expect(connection.indexes("tickets").any? { |idx| idx.name == "index_tickets_allocation_cancellation_reason" }).to be true

        context.run(:up, 20261204050540)

        validated_fks = connection.foreign_keys("sponsor_comp_corrections").reject { |fk| fk.options[:validate] == false }
        expect(validated_fks.size).to eq(5)
        check_after = connection.check_constraints("inventory_allocations").find { |c| c.name == "inventory_allocations_corrected_quantity_nonnegative" }
        expect(check_after).to be_present
        expect(check_after.validated?).to be true
      ensure
        context.run(:up, 20261204050500) unless connection.table_exists?(:sponsor_comp_corrections)
        unless connection.indexes("tickets").any? { |idx| idx.name == "index_tickets_allocation_cancellation_reason" }
          context.run(:up, 20261204050520)
        end
        validated = connection.foreign_keys("sponsor_comp_corrections").all? { |fk| fk.options[:validate] != false }
        context.run(:up, 20261204050540) unless validated && context.get_all_versions.include?(20261204050540)
        InventoryAllocation.reset_column_information
        SponsorCompCorrection.reset_column_information
      end
    end
  end
end

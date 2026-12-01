# frozen_string_literal: true

class TrackInventoryAllocationReturns < ActiveRecord::Migration[8.0]
  disable_ddl_transaction!

  RELEASE_INDEX = "index_unsettled_allocations_on_auto_release_at"
  TICKET_INDEX = "index_tickets_on_inventory_allocation_id"

  def up
    add_column :tickets, :inventory_allocation_id, :bigint, if_not_exists: true
    add_valid_index :tickets, :inventory_allocation_id, TICKET_INDEX, "inventory_allocation_id IS NOT NULL"
    add_foreign_key :tickets, :inventory_allocations, validate: false, if_not_exists: true
    validate_foreign_key :tickets, :inventory_allocations

    add_valid_index :inventory_allocations, :auto_release_at, RELEASE_INDEX,
      "auto_release_at IS NOT NULL AND quantity > issued_quantity + released_quantity"
    remove_index :inventory_allocations, name: "index_inventory_allocations_on_auto_release_at", algorithm: :concurrently, if_exists: true
  end

  def down
    add_index :inventory_allocations, :auto_release_at, where: "auto_release_at IS NOT NULL",
      algorithm: :concurrently, if_not_exists: true
    remove_index :inventory_allocations, name: RELEASE_INDEX, algorithm: :concurrently, if_exists: true
    remove_reference :tickets, :inventory_allocation, foreign_key: true
  end

  private

  def add_valid_index(table, column, name, predicate)
    index = connection.indexes(table).find { |candidate| candidate.name == name }
    remove_index table, name: name, algorithm: :concurrently if index && !index.valid?
    add_index table, column, name: name, where: predicate, algorithm: :concurrently, if_not_exists: true
  end
end

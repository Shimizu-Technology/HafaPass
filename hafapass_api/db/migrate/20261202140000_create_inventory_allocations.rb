# frozen_string_literal: true

class CreateInventoryAllocations < ActiveRecord::Migration[8.0]
  disable_ddl_transaction!

  GUEST_INDEX = "index_guest_list_entries_on_inventory_allocation_id"

  def up
    create_table :inventory_allocations, if_not_exists: true do |t|
      t.references :ticket_type, null: false, foreign_key: true
      t.string :name, null: false
      t.string :purpose, null: false
      t.string :sales_location
      t.datetime :auto_release_at
      t.integer :quantity, null: false
      t.integer :issued_quantity, null: false, default: 0
      t.integer :released_quantity, null: false, default: 0
      t.timestamps
      t.index :auto_release_at, where: "auto_release_at IS NOT NULL"
      t.check_constraint "quantity > 0 AND issued_quantity >= 0 AND released_quantity >= 0 AND issued_quantity + released_quantity <= quantity",
        name: "inventory_allocations_valid_quantities"
    end

    create_table :inventory_allocation_draws, if_not_exists: true do |t|
      t.references :inventory_allocation, null: false, foreign_key: true
      t.references :inventory_hold, null: false, index: false, foreign_key: { on_delete: :cascade }
      t.integer :quantity, null: false
      t.index [:inventory_hold_id, :inventory_allocation_id], unique: true, name: "index_allocation_draws_on_hold_and_allocation"
      t.check_constraint "quantity > 0", name: "inventory_allocation_draws_positive_quantity"
    end

    add_column :guest_list_entries, :inventory_allocation_id, :bigint, if_not_exists: true
    guest_index = connection.indexes(:guest_list_entries).find { |index| index.name == GUEST_INDEX }
    remove_index :guest_list_entries, name: GUEST_INDEX, algorithm: :concurrently if guest_index && !guest_index.valid?
    add_index :guest_list_entries, :inventory_allocation_id, name: GUEST_INDEX, algorithm: :concurrently, if_not_exists: true
    add_foreign_key :guest_list_entries, :inventory_allocations, validate: false, if_not_exists: true
    validate_foreign_key :guest_list_entries, :inventory_allocations
    add_column :inventory_holds, :allocation_drawn, :boolean, null: false, default: false, if_not_exists: true
  end

  def down
    remove_reference :guest_list_entries, :inventory_allocation, foreign_key: true
    remove_column :inventory_holds, :allocation_drawn
    drop_table :inventory_allocation_draws
    drop_table :inventory_allocations
  end
end

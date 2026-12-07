# frozen_string_literal: true

class AddCorrectionJournalAndCounter < ActiveRecord::Migration[7.2]
  def up
    safety_assured do
      execute "LOCK TABLE sponsor_packages, inventory_allocations, tickets, users IN SHARE ROW EXCLUSIVE MODE NOWAIT"
    end

    add_column :inventory_allocations, :corrected_quantity, :integer, null: false, default: 0

    create_table :sponsor_comp_corrections do |t|
      t.references :sponsor_package, null: false, foreign_key: true
      t.references :inventory_allocation, null: false, foreign_key: true
      t.references :old_ticket, null: false, foreign_key: { to_table: :tickets }
      t.references :replacement_ticket, null: false, foreign_key: { to_table: :tickets }
      t.references :actor, null: false, foreign_key: { to_table: :users }
      t.string :request_key_digest, null: false, limit: 64
      t.string :request_digest, null: false, limit: 64
      t.integer :old_face_value_cents
      t.integer :replacement_face_value_cents
      t.timestamps
    end

    add_index :sponsor_comp_corrections, :old_ticket_id, unique: true,
      name: "index_sponsor_comp_corrections_unique_old_ticket"
    add_index :sponsor_comp_corrections, [:sponsor_package_id, :request_key_digest], unique: true,
      name: "index_sponsor_comp_corrections_unique_package_key"

    add_check_constraint :inventory_allocations, "corrected_quantity >= 0",
      name: "inventory_allocations_corrected_quantity_nonnegative", validate: false
  end

  def down
    remove_check_constraint :inventory_allocations, name: "inventory_allocations_corrected_quantity_nonnegative"
    drop_table :sponsor_comp_corrections
    remove_column :inventory_allocations, :corrected_quantity
  end
end

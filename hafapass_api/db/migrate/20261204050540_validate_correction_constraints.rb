# frozen_string_literal: true

class ValidateCorrectionConstraints < ActiveRecord::Migration[7.2]
  def change
    validate_check_constraint :inventory_allocations, name: "inventory_allocations_corrected_quantity_nonnegative"
    validate_foreign_key :sponsor_comp_corrections, :sponsor_packages
    validate_foreign_key :sponsor_comp_corrections, :inventory_allocations
    validate_foreign_key :sponsor_comp_corrections, column: :old_ticket_id
    validate_foreign_key :sponsor_comp_corrections, column: :replacement_ticket_id
    validate_foreign_key :sponsor_comp_corrections, column: :actor_id
  end
end

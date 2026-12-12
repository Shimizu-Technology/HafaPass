# frozen_string_literal: true

# p1.17c validates the NOT VALID check constraint and foreign keys from 050500
# after the concurrent index lands in 050520. Runs in a short transaction
# without blocking live writers behind an ACCESS EXCLUSIVE schema lock.
class ValidateCorrectionConstraints < ActiveRecord::Migration[8.1]
  def up
    validate_check_constraint :inventory_allocations, name: "inventory_allocations_corrected_quantity_nonnegative"
    validate_foreign_key :sponsor_comp_corrections, :sponsor_packages
    validate_foreign_key :sponsor_comp_corrections, :inventory_allocations
    validate_foreign_key :sponsor_comp_corrections, column: :old_ticket_id
    validate_foreign_key :sponsor_comp_corrections, column: :replacement_ticket_id
    validate_foreign_key :sponsor_comp_corrections, column: :actor_id
  end

  def down
    # PostgreSQL cannot un-validate constraints in place without an unsafe
    # ACCESS EXCLUSIVE drop and re-add. Validated constraints remain in place
    # cleanly; removing them belongs to 050500's down path.
  end
end

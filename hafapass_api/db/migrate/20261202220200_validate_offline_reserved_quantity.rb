# frozen_string_literal: true

class ValidateOfflineReservedQuantity < ActiveRecord::Migration[8.0]
  def up
    validate_check_constraint :inventory_allocations, name: "inventory_allocations_offline_reserved_nonnegative"
  end

  def down
    # Validation leaves the same constraint and enforcement in place.
  end
end

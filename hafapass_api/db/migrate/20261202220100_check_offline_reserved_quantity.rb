# frozen_string_literal: true

class CheckOfflineReservedQuantity < ActiveRecord::Migration[8.0]
  def change
    add_check_constraint :inventory_allocations, "offline_reserved_quantity >= 0",
      name: "inventory_allocations_offline_reserved_nonnegative", validate: false
  end
end

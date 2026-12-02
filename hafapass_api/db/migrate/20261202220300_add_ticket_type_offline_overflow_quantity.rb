# frozen_string_literal: true

class AddTicketTypeOfflineOverflowQuantity < ActiveRecord::Migration[8.0]
  def change
    add_column :ticket_types, :offline_overflow_quantity, :integer, null: false, default: 0
    add_check_constraint :ticket_types, "offline_overflow_quantity >= 0",
      name: "ticket_types_offline_overflow_nonnegative", validate: false
    add_check_constraint :ticket_types, "quantity_sold <= quantity_available::bigint + offline_overflow_quantity",
      name: "ticket_types_sold_within_capacity_including_offline_overflow", validate: false
  end
end

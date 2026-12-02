# frozen_string_literal: true

class RemoveOriginalTicketTypeSoldLimit < ActiveRecord::Migration[8.0]
  def change
    remove_check_constraint :ticket_types, "quantity_sold <= quantity_available",
      name: "ticket_types_sold_within_capacity"
  end
end

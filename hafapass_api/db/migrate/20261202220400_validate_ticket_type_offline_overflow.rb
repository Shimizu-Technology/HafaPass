# frozen_string_literal: true

class ValidateTicketTypeOfflineOverflow < ActiveRecord::Migration[8.0]
  def up
    validate_check_constraint :ticket_types, name: "ticket_types_offline_overflow_nonnegative"
    validate_check_constraint :ticket_types, name: "ticket_types_sold_within_capacity_including_offline_overflow"
  end

  def down
    # Validation leaves the same constraints and enforcement in place.
  end
end

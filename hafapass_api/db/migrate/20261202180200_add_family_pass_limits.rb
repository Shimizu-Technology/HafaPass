# frozen_string_literal: true

class AddFamilyPassLimits < ActiveRecord::Migration[8.1]
  def change
    add_check_constraint :ticket_types, "admissions_per_night BETWEEN 1 AND 10",
      name: "ticket_types_admissions_per_night_valid", validate: false
    add_check_constraint :ticket_types, "pass_transfer_cap >= 0",
      name: "ticket_types_pass_transfer_cap_nonnegative", validate: false
  end
end

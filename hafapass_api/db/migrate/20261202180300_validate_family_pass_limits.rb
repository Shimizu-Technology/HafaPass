# frozen_string_literal: true

class ValidateFamilyPassLimits < ActiveRecord::Migration[8.1]
  def up
    validate_check_constraint :ticket_types, name: "ticket_types_admissions_per_night_valid"
    validate_check_constraint :ticket_types, name: "ticket_types_pass_transfer_cap_nonnegative"
  end

  def down
    # Validation adds no schema objects. The preceding migration removes the checks.
  end
end

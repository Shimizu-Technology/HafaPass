# frozen_string_literal: true

class ValidateAgeRestrictionOverride < ActiveRecord::Migration[8.1]
  def up
    validate_check_constraint :ticket_types, name: "ticket_types_age_restriction_override_valid"
  end

  def down
    # The constraint remains valid; nothing to undo.
  end
end

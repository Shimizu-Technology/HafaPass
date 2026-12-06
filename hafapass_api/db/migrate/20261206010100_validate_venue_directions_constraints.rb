# frozen_string_literal: true

class ValidateVenueDirectionsConstraints < ActiveRecord::Migration[8.1]
  def up
    validate_check_constraint :venues, name: "venues_coordinates_valid"
    validate_check_constraint :events, name: "events_coordinates_valid"
    validate_check_constraint :events, name: "events_getting_there_notes_length"
  end

  def down
    # Validation adds no schema objects. The preceding migration removes the checks.
  end
end

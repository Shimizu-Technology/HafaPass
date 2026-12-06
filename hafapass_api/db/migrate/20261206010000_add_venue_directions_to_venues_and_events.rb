# frozen_string_literal: true

class AddVenueDirectionsToVenuesAndEvents < ActiveRecord::Migration[8.1]
  def change
    add_column :venues, :latitude, :decimal, precision: 10, scale: 6
    add_column :venues, :longitude, :decimal, precision: 10, scale: 6

    add_column :events, :latitude, :decimal, precision: 10, scale: 6
    add_column :events, :longitude, :decimal, precision: 10, scale: 6
    add_column :events, :getting_there_notes, :text

    add_check_constraint :venues,
      "(latitude IS NULL AND longitude IS NULL) OR (latitude BETWEEN -90 AND 90 AND longitude BETWEEN -180 AND 180)",
      name: "venues_coordinates_valid",
      validate: false
    add_check_constraint :events,
      "(latitude IS NULL AND longitude IS NULL) OR (latitude BETWEEN -90 AND 90 AND longitude BETWEEN -180 AND 180)",
      name: "events_coordinates_valid",
      validate: false
    add_check_constraint :events,
      "getting_there_notes IS NULL OR char_length(getting_there_notes) <= 500",
      name: "events_getting_there_notes_length",
      validate: false
  end
end

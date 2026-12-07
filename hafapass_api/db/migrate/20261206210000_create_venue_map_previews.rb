# frozen_string_literal: true

class CreateVenueMapPreviews < ActiveRecord::Migration[8.1]
  def change
    create_table :venue_map_previews do |t|
      t.string :lookup_key, null: false
      t.string :content_type, null: false, default: "image/jpeg"
      t.binary :image_data, null: false
      t.integer :byte_size, null: false
      t.integer :width, null: false
      t.integer :height, null: false
      t.datetime :fetched_at, null: false
      t.datetime :expires_at, null: false

      t.timestamps

      t.index :lookup_key, unique: true
      t.check_constraint "byte_size > 0", name: "venue_map_previews_byte_size_positive"
      t.check_constraint "width > 0 AND height > 0", name: "venue_map_previews_dimensions_positive"
    end
  end
end

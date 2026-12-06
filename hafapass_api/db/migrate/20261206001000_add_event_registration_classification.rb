# frozen_string_literal: true

class AddEventRegistrationClassification < ActiveRecord::Migration[8.1]
  def change
    reversible do |dir|
      dir.up { safety_assured { execute "SET LOCAL lock_timeout = '2s'" } }
    end
    add_column :events, :registration_only, :boolean, default: false, null: false
    add_column :events, :external_id, :string, limit: 40
    add_column :events, :first_stock_reserved_at, :timestamptz
    add_check_constraint :events, "length(btrim(external_id)) > 0",
      name: "events_external_id_nonblank", validate: false
  end
end

# frozen_string_literal: true

class AddFamilyPassSettings < ActiveRecord::Migration[8.1]
  def change
    add_column :ticket_types, :admissions_per_night, :integer, default: 1, null: false
    add_column :ticket_types, :pass_transfer_cap, :integer, default: 1, null: false
    add_column :events, :admission_manifest_generation, :bigint, default: 0, null: false
    add_column :tickets, :pass_admission_number, :integer, default: 1, null: false
  end
end

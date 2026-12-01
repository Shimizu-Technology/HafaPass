# frozen_string_literal: true

class CreateOfflineCashPacks < ActiveRecord::Migration[8.0]
  def change
    create_table :offline_cash_packs do |t|
      t.references :event, null: false, foreign_key: { on_delete: :cascade }
      t.bigint :seller_id, null: false
      t.string :device_id, null: false
      t.string :sales_location, null: false
      t.datetime :opens_at, null: false
      t.datetime :expires_at, null: false
      t.datetime :closed_at
      t.jsonb :lines, null: false
      t.timestamps
      t.index [:event_id, :seller_id, :device_id], unique: true, where: "closed_at IS NULL",
        name: "index_offline_cash_packs_on_open_device"
    end

    add_column :inventory_allocations, :offline_reserved_quantity, :integer, default: 0, null: false
    add_column :orders, :offline_cash_details, :jsonb
  end
end

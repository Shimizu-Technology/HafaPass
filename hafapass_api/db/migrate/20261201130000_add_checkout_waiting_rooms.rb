# frozen_string_literal: true

class AddCheckoutWaitingRooms < ActiveRecord::Migration[8.1]
  def change
    add_column :events, :checkout_waiting_room_enabled, :boolean, null: false, default: false

    create_table :checkout_waiting_rooms do |t|
      t.references :event, null: false, index: { unique: true }, foreign_key: { on_delete: :cascade }
      t.integer :admissions_per_second, null: false, default: 3
      t.integer :generation, null: false, default: 1
      t.datetime :next_admission_at
      t.timestamps
      t.check_constraint "admissions_per_second BETWEEN 1 AND 30", name: "checkout_waiting_room_rate"
    end

    create_table :checkout_waiting_room_entries do |t|
      t.references :checkout_waiting_room, null: false, index: false, foreign_key: { on_delete: :cascade }
      t.references :order, index: { unique: true }, foreign_key: { on_delete: :nullify }
      t.integer :generation, null: false
      t.string :visitor_digest, null: false
      t.datetime :admitted_at
      t.datetime :expires_at
      t.datetime :retired_at
      t.datetime :consumed_at
      t.timestamps
      t.index [:checkout_waiting_room_id, :generation, :visitor_digest], unique: true, where: "retired_at IS NULL",
        name: "checkout_waiting_room_current_visitor"
      t.index [:checkout_waiting_room_id, :generation, :id], where: "admitted_at IS NULL AND retired_at IS NULL",
        name: "checkout_waiting_room_fifo"
      t.index [:checkout_waiting_room_id, :generation], name: "checkout_waiting_room_counts"
      t.check_constraint "(admitted_at IS NULL) = (expires_at IS NULL)", name: "checkout_waiting_room_admission_expiry"
    end
  end
end

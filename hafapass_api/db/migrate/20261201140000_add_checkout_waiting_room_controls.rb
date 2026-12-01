# frozen_string_literal: true

class AddCheckoutWaitingRoomControls < ActiveRecord::Migration[8.1]
  def change
    add_column :checkout_waiting_rooms, :enabled_at, :datetime
    add_column :checkout_waiting_rooms, :head_entry_id, :bigint
    add_column :checkout_waiting_rooms, :sales_open_at, :datetime
    add_column :checkout_waiting_room_entries, :ip_digest, :string
    add_column :checkout_waiting_room_entries, :last_seen_at, :datetime
  end
end

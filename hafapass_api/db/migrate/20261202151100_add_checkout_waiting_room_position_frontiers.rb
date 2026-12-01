# frozen_string_literal: true

class AddCheckoutWaitingRoomPositionFrontiers < ActiveRecord::Migration[8.1]
  def up
    add_column :checkout_waiting_rooms, :position_frontiers, :jsonb, default: {}, null: false, if_not_exists: true
  end

  def down
    remove_column :checkout_waiting_rooms, :position_frontiers, if_exists: true
  end
end

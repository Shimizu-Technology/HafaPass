# frozen_string_literal: true

class IndexCheckoutWaitingRoomControls < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  TABLE = :checkout_waiting_room_entries
  NETWORK_INDEX = "checkout_waiting_room_live_network"
  CREATED_INDEX = "index_checkout_waiting_room_entries_on_created_at"

  def up
    remove_invalid_index(NETWORK_INDEX)
    add_index TABLE, [:checkout_waiting_room_id, :generation, :ip_digest],
      where: "retired_at IS NULL AND consumed_at IS NULL", name: NETWORK_INDEX, algorithm: :concurrently, if_not_exists: true
    remove_invalid_index(CREATED_INDEX)
    add_index TABLE, :created_at, name: CREATED_INDEX, algorithm: :concurrently, if_not_exists: true
  end

  def down
    [CREATED_INDEX, NETWORK_INDEX].each do |name|
      remove_index TABLE, name: name, algorithm: :concurrently, if_exists: true
    end
  end

  private

  def remove_invalid_index(name)
    index = connection.indexes(TABLE).find { |item| item.name == name }
    remove_index TABLE, name: name, algorithm: :concurrently if index && !index.valid?
  end
end

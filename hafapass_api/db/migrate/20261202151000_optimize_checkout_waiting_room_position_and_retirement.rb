# frozen_string_literal: true

class OptimizeCheckoutWaitingRoomPositionAndRetirement < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  ROOMS_TABLE = :checkout_waiting_rooms
  ENTRIES_TABLE = :checkout_waiting_room_entries
  RETIRED_VISITOR_INDEX = "checkout_waiting_room_retired_visitor"

  def up
    add_column ROOMS_TABLE, :position_frontier_id, :bigint, if_not_exists: true

    remove_invalid_index(ENTRIES_TABLE, RETIRED_VISITOR_INDEX)
    add_index ENTRIES_TABLE, [:checkout_waiting_room_id, :generation, :visitor_digest],
      where: "retired_at IS NOT NULL",
      name: RETIRED_VISITOR_INDEX,
      algorithm: :concurrently,
      if_not_exists: true
  end

  def down
    remove_index ENTRIES_TABLE, name: RETIRED_VISITOR_INDEX, algorithm: :concurrently, if_exists: true
    remove_column ROOMS_TABLE, :position_frontier_id, if_exists: true
  end

  private

  def remove_invalid_index(table, name)
    index = connection.indexes(table).find { |item| item.name == name }
    remove_index table, name: name, algorithm: :concurrently if index && !index.valid?
  end
end

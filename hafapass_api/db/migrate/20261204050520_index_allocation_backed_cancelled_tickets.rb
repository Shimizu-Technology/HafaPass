# frozen_string_literal: true

class IndexAllocationBackedCancelledTickets < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def change
    add_index :tickets, [:inventory_allocation_id, :cancellation_reason],
      where: "inventory_allocation_id IS NOT NULL AND cancellation_reason IS NOT NULL",
      algorithm: :concurrently,
      name: "index_tickets_allocation_cancellation_reason"
  end
end

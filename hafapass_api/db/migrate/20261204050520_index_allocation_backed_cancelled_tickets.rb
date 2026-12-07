# frozen_string_literal: true

class IndexAllocationBackedCancelledTickets < ActiveRecord::Migration[7.2]
  disable_ddl_transaction!

  def change
    add_index :tickets, [:inventory_allocation_id, :cancellation_reason],
      where: "inventory_allocation_id IS NOT NULL AND cancellation_reason IS NOT NULL",
      algorithm: :concurrently,
      name: "index_tickets_allocation_cancellation_reason"
  end
end

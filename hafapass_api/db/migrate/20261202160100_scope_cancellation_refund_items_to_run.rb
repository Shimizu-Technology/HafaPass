# frozen_string_literal: true

# A pass order belongs to its pass event, but each cancelled included night
# now gives it a refund item in that night's run. One item per order per run
# replaces one item per order. Dropping a uniqueness rule never breaks the old
# API, which only ever creates one item per order.
class ScopeCancellationRefundItemsToRun < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def up
    add_index :event_cancellation_refund_items, [:event_cancellation_refund_run_id, :order_id], unique: true,
      name: "index_cancellation_refund_items_on_run_and_order", algorithm: :concurrently, if_not_exists: true
    add_index :event_cancellation_refund_items, :order_id,
      name: "index_cancellation_refund_items_on_order", algorithm: :concurrently, if_not_exists: true
    remove_index :event_cancellation_refund_items, name: "index_event_cancellation_refund_items_on_order_id",
      algorithm: :concurrently, if_exists: true
  end

  def down
    add_index :event_cancellation_refund_items, :order_id, unique: true,
      name: "index_event_cancellation_refund_items_on_order_id", algorithm: :concurrently, if_not_exists: true
    remove_index :event_cancellation_refund_items, name: "index_cancellation_refund_items_on_order",
      algorithm: :concurrently, if_exists: true
    remove_index :event_cancellation_refund_items, name: "index_cancellation_refund_items_on_run_and_order",
      algorithm: :concurrently, if_exists: true
  end
end

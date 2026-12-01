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

  # Rolling back to one item per order is possible only while no order has
  # items in two runs. Once a pass order has a share in two cancelled nights'
  # runs, recovery is forward-only: those items are refund history and are
  # never deleted to make the old index fit.
  def down
    shared = select_value(<<~SQL).to_i
      SELECT COUNT(*) FROM (
        SELECT order_id FROM event_cancellation_refund_items GROUP BY order_id HAVING COUNT(*) > 1
      ) shared_orders
    SQL
    if shared.positive?
      raise ActiveRecord::IrreversibleMigration,
        "#{shared} order(s) have cancellation refund items in more than one run (pass shares for several " \
        "cancelled nights). One item per order cannot be restored without deleting refund history; fix forward instead."
    end

    add_index :event_cancellation_refund_items, :order_id, unique: true,
      name: "index_event_cancellation_refund_items_on_order_id", algorithm: :concurrently, if_not_exists: true
    remove_index :event_cancellation_refund_items, name: "index_cancellation_refund_items_on_order",
      algorithm: :concurrently, if_exists: true
    remove_index :event_cancellation_refund_items, name: "index_cancellation_refund_items_on_run_and_order",
      algorithm: :concurrently, if_exists: true
  end
end

# frozen_string_literal: true

# Rolling back the pass-night refund migrations (20261202160100 to 160300)
# is safe only while nothing depends on what they added. Every one of their
# down methods calls check! first, so a rollback refuses before the first
# step changes anything, including the concurrent index drops that run
# outside a transaction.
module PassNightRollbackGuard
  module_function

  def check!(connection)
    shared = connection.select_value(<<~SQL).to_i
      SELECT COUNT(*) FROM (
        SELECT order_id FROM event_cancellation_refund_items GROUP BY order_id HAVING COUNT(*) > 1
      ) shared_orders
    SQL
    if shared.positive?
      raise ActiveRecord::IrreversibleMigration,
        "#{shared} order(s) have cancellation refund items in more than one run (pass shares for several " \
        "cancelled nights). One item per order cannot be restored without deleting refund history; fix forward instead."
    end
    if connection.column_exists?(:tickets, :pass_night_event_ids)
      check_basis!(connection)
    end
    check_pass_items!(connection)
  end

  # Rolling 160200 back moves pass-night items onto
  # event_cancellation_refund_run_id, where the previous release's job would
  # refund each one as the pass order's whole balance.
  def check_pass_items!(connection)
    return unless connection.column_exists?(:event_cancellation_refund_items, :kind)
    return unless connection.select_value("SELECT 1 FROM event_cancellation_refund_items WHERE kind = 1 LIMIT 1")

    raise ActiveRecord::IrreversibleMigration,
      "Pass-night refund items exist. The previous release would refund each as a whole pass order; fix forward instead."
  end

  def check_basis!(connection)
    # Running 160200 up again rebuilds each pass's basis from its current
    # night tickets, which would turn a bonus night added after purchase
    # into a paid one and change later shares.
    differs = connection.select_value(<<~SQL)
      SELECT 1 FROM tickets parent
      WHERE parent.pass_night_event_ids IS NOT NULL
        AND parent.pass_night_event_ids IS DISTINCT FROM ARRAY(
          SELECT child.event_id FROM tickets child WHERE child.parent_ticket_id = parent.id ORDER BY child.event_id
        )::bigint[]
      LIMIT 1
    SQL
    return unless differs

    raise ActiveRecord::IrreversibleMigration,
      "A pass has a purchase-time night basis that its night tickets no longer match (a night was added " \
      "after purchase). Rolling back would lose it; fix forward instead."
  end
end

# frozen_string_literal: true

# Round 2 of pro-rated pass refunds (P2-1).
#
# Pass-night items move to their own run reference (pass_night_run_id) and
# leave event_cancellation_refund_run_id empty. The previous release's refund
# job, cash and card recording, and retry all reach items only through
# event_cancellation_refund_run_id (run.items), so an old worker running
# during a rolling deploy never sees a pass share and never refunds the whole
# pass order instead of it.
#
# A pass ticket also records the nights it was bought with. Its share of a
# cancelled night is the pass price divided by that count, so a night added
# later is a bonus that refunds nothing. Existing passes take their current
# child tickets.
class SeparatePassNightRefundItems < ActiveRecord::Migration[8.1]
  def up
    add_column :event_cancellation_refund_items, :pass_night_run_id, :bigint, if_not_exists: true
    change_column_null :event_cancellation_refund_items, :event_cancellation_refund_run_id, true
    add_foreign_key :event_cancellation_refund_items, :event_cancellation_refund_runs, column: :pass_night_run_id,
      validate: false, if_not_exists: true
    add_column :tickets, :pass_night_event_ids, :bigint, array: true, if_not_exists: true

    safety_assured do
      execute <<~SQL
        UPDATE event_cancellation_refund_items
        SET pass_night_run_id = event_cancellation_refund_run_id, event_cancellation_refund_run_id = NULL
        WHERE kind = 1 AND pass_night_run_id IS NULL
      SQL
      execute <<~SQL
        UPDATE tickets parent
        SET pass_night_event_ids = ARRAY(
          SELECT child.event_id FROM tickets child WHERE child.parent_ticket_id = parent.id ORDER BY child.event_id
        )
        WHERE parent.parent_ticket_id IS NULL AND parent.pass_night_event_ids IS NULL
          AND EXISTS (SELECT 1 FROM tickets child WHERE child.parent_ticket_id = parent.id)
      SQL
    end

    add_check_constraint :event_cancellation_refund_items,
      "(kind = 0 AND event_cancellation_refund_run_id IS NOT NULL AND pass_night_run_id IS NULL) OR " \
      "(kind = 1 AND pass_night_run_id IS NOT NULL AND event_cancellation_refund_run_id IS NULL)",
      name: "event_cancellation_refund_items_run_matches_kind", validate: false
  end

  def down
    # Running up again rebuilds each pass's basis from its current night
    # tickets, which would turn a bonus night added after purchase into a paid
    # one and change later shares. Refuse while any recorded basis differs
    # from what the rebuild would produce.
    rebuilt_basis_differs = select_value(<<~SQL)
      SELECT 1 FROM tickets parent
      WHERE parent.pass_night_event_ids IS NOT NULL
        AND parent.pass_night_event_ids IS DISTINCT FROM ARRAY(
          SELECT child.event_id FROM tickets child WHERE child.parent_ticket_id = parent.id ORDER BY child.event_id
        )::bigint[]
      LIMIT 1
    SQL
    if rebuilt_basis_differs
      raise ActiveRecord::IrreversibleMigration,
        "A pass has a purchase-time night basis that its night tickets no longer match (a night was added " \
        "after purchase). Rolling back would lose it; fix forward instead."
    end

    remove_check_constraint :event_cancellation_refund_items, name: "event_cancellation_refund_items_run_matches_kind",
      if_exists: true
    safety_assured do
      execute <<~SQL
        UPDATE event_cancellation_refund_items
        SET event_cancellation_refund_run_id = pass_night_run_id
        WHERE kind = 1 AND event_cancellation_refund_run_id IS NULL
      SQL
    end
    remove_foreign_key :event_cancellation_refund_items, column: :pass_night_run_id, if_exists: true
    remove_column :event_cancellation_refund_items, :pass_night_run_id, if_exists: true
    change_column_null :event_cancellation_refund_items, :event_cancellation_refund_run_id, false
    remove_column :tickets, :pass_night_event_ids, if_exists: true
  end
end

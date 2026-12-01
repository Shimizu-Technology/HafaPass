# frozen_string_literal: true

require Rails.root.join("lib/pass_night_rollback_guard")

# One pass-night item per pass order per cancelled night, and the checks the
# previous migration added unvalidated.
class IndexPassNightRefundItems < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def up
    add_index :event_cancellation_refund_items, [:pass_night_run_id, :order_id], unique: true,
      where: "pass_night_run_id IS NOT NULL", name: "index_cancellation_refund_items_on_pass_run_and_order",
      algorithm: :concurrently, if_not_exists: true
    validate_foreign_key :event_cancellation_refund_items, column: :pass_night_run_id
    validate_check_constraint :event_cancellation_refund_items, name: "event_cancellation_refund_items_run_matches_kind"
  end

  def down
    PassNightRollbackGuard.check!(connection)
    remove_index :event_cancellation_refund_items, name: "index_cancellation_refund_items_on_pass_run_and_order",
      algorithm: :concurrently, if_exists: true
  end
end

# frozen_string_literal: true

# Pro-rated pass refunds when an included night is cancelled (P2-1).
# Additive only: the old API ignores these columns, and every new column has
# a default, so a rolling deploy can run either release against this schema.
class AddPassNightRefunds < ActiveRecord::Migration[8.1]
  def up
    # On by default: a cancelled night refunds each pass holder's share.
    add_column :event_series, :pass_night_refunds_enabled, :boolean, default: true, null: false, if_not_exists: true
    # 0 = the order's own balance (the original behaviour), 1 = a pass
    # order's pro-rated share for a cancelled included night.
    add_column :event_cancellation_refund_items, :kind, :integer, default: 0, null: false, if_not_exists: true
    # { "<parent ticket id>" => cents } fixed when the night is cancelled.
    add_column :event_cancellation_refund_items, :pass_ticket_shares, :jsonb, default: {}, null: false, if_not_exists: true
    # Set when an included night is cancelled so new buyers don't pay the
    # full pass price for fewer nights. Cleared by the organizer.
    add_column :ticket_types, :sales_paused_at, :datetime, if_not_exists: true
    add_column :ticket_types, :sales_pause_reason, :string, if_not_exists: true
  end

  def down
    remove_column :ticket_types, :sales_pause_reason, if_exists: true
    remove_column :ticket_types, :sales_paused_at, if_exists: true
    remove_column :event_cancellation_refund_items, :pass_ticket_shares, if_exists: true
    remove_column :event_cancellation_refund_items, :kind, if_exists: true
    remove_column :event_series, :pass_night_refunds_enabled, if_exists: true
  end
end

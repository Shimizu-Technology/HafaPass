# frozen_string_literal: true

class AddDeliveryContentFinalizationAndPurge < ActiveRecord::Migration[8.1]
  def up
    add_column :message_deliveries, :content_finalized_at, :datetime
    add_column :message_deliveries, :content_purged_at, :datetime

    add_check_constraint :message_deliveries,
      "content_purged_at IS NULL OR (content_finalized_at IS NOT NULL AND content_purged_at >= content_finalized_at)",
      name: "message_deliveries_content_purge_requires_finalized",
      validate: false

    add_check_constraint :message_deliveries,
      "content_purged_at IS NULL OR (" \
      "content_replay_blocked_at IS NOT NULL AND content_replay_block_reason IS NOT NULL AND " \
      "outbound_payload = '{}'::jsonb AND encrypted_outbound_payload IS NULL AND " \
      "outbound_wire_body IS NULL AND encrypted_outbound_wire_body IS NULL AND wire_body_digest IS NULL)",
      name: "message_deliveries_content_purge_clears_content",
      validate: false
  end

  def down
    remove_check_constraint :message_deliveries, name: "message_deliveries_content_purge_clears_content"
    remove_check_constraint :message_deliveries, name: "message_deliveries_content_purge_requires_finalized"

    safety_assured do
      remove_column :message_deliveries, :content_purged_at
      remove_column :message_deliveries, :content_finalized_at
    end
  end
end

# frozen_string_literal: true

class AddEncryptedDeliveryContentAndReplayBlock < ActiveRecord::Migration[8.1]
  def up
    add_column :message_deliveries, :encrypted_outbound_payload, :text
    add_column :message_deliveries, :encrypted_outbound_wire_body, :text
    add_column :message_deliveries, :content_replay_blocked_at, :datetime
    add_column :message_deliveries, :content_replay_block_reason, :string, limit: 32

    add_check_constraint :message_deliveries,
      "(content_replay_blocked_at IS NULL AND content_replay_block_reason IS NULL) OR " \
      "(content_replay_blocked_at IS NOT NULL AND content_replay_block_reason IS NOT NULL AND content_replay_block_reason::text = ANY (ARRAY['privacy_redacted'::text, 'content_purged'::text]))",
      name: "message_deliveries_content_replay_block_consistency",
      validate: false

    add_check_constraint :message_deliveries,
      "(outbound_wire_body IS NULL AND encrypted_outbound_wire_body IS NULL AND wire_body_digest IS NULL) OR " \
      "(outbound_wire_body IS NOT NULL AND encrypted_outbound_wire_body IS NULL AND wire_body_digest IS NOT NULL " \
      "AND wire_body_digest::text = encode(sha256(convert_to(outbound_wire_body, 'UTF8'::name)), 'hex'::text)) OR " \
      "(outbound_wire_body IS NULL AND encrypted_outbound_wire_body IS NOT NULL AND encrypted_outbound_wire_body <> '' " \
      "AND wire_body_digest IS NOT NULL AND wire_body_digest::text ~ '^[0-9a-f]{64}$')",
      name: "message_deliveries_dual_wire_digest_valid",
      validate: false

    add_check_constraint :message_deliveries,
      "NOT (outbound_payload <> '{}'::jsonb AND encrypted_outbound_payload IS NOT NULL) AND " \
      "NOT (outbound_payload <> '{}'::jsonb AND encrypted_outbound_wire_body IS NOT NULL) AND " \
      "NOT (encrypted_outbound_payload IS NOT NULL AND outbound_wire_body IS NOT NULL)",
      name: "message_deliveries_single_content_format",
      validate: false
  end

  def down
    # Take the table-level lock before reading so no concurrent writer can commit
    # encrypted or replay-blocked rows between this guard and the DDL below.
    safety_assured { execute "LOCK TABLE message_deliveries IN ACCESS EXCLUSIVE MODE" }
    if select_value(<<~SQL.squish)
      SELECT 1 FROM message_deliveries
      WHERE encrypted_outbound_payload IS NOT NULL
         OR encrypted_outbound_wire_body IS NOT NULL
         OR content_replay_blocked_at IS NOT NULL
         OR content_replay_block_reason IS NOT NULL
      LIMIT 1
    SQL
      raise ActiveRecord::IrreversibleMigration,
        "Reconcile or purge encrypted/blocked message deliveries before removing encrypted delivery columns"
    end

    remove_check_constraint :message_deliveries, name: "message_deliveries_single_content_format"
    remove_check_constraint :message_deliveries, name: "message_deliveries_dual_wire_digest_valid"
    remove_check_constraint :message_deliveries, name: "message_deliveries_content_replay_block_consistency"

    safety_assured do
      remove_column :message_deliveries, :content_replay_block_reason
      remove_column :message_deliveries, :content_replay_blocked_at
      remove_column :message_deliveries, :encrypted_outbound_wire_body
      remove_column :message_deliveries, :encrypted_outbound_payload
    end
  end
end

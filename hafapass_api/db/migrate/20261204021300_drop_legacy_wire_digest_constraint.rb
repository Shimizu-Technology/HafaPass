# frozen_string_literal: true

class DropLegacyWireDigestConstraint < ActiveRecord::Migration[8.1]
  def up
    remove_check_constraint :message_deliveries, name: "message_deliveries_wire_digest_matches"
  end

  def down
    # Use only after draining delivery writers. Keep the compatibility guard
    # and validation atomic so a concurrent worker cannot invalidate the check.
    safety_assured { execute "LOCK TABLE message_deliveries IN ACCESS EXCLUSIVE MODE" }
    if select_value(<<~SQL.squish)
      SELECT 1 FROM message_deliveries
      WHERE encrypted_outbound_payload IS NOT NULL
         OR encrypted_outbound_wire_body IS NOT NULL
         OR content_replay_blocked_at IS NOT NULL
         OR content_replay_block_reason IS NOT NULL
         OR (outbound_wire_body IS NULL AND wire_body_digest IS NOT NULL)
      LIMIT 1
    SQL
      raise ActiveRecord::IrreversibleMigration,
        "Reconcile or purge encrypted or replay-blocked deliveries and orphan digests before restoring the legacy wire check"
    end

    add_check_constraint :message_deliveries,
      "outbound_wire_body IS NULL AND wire_body_digest IS NULL OR " \
      "outbound_wire_body IS NOT NULL AND wire_body_digest IS NOT NULL AND " \
      "wire_body_digest::text = encode(sha256(convert_to(outbound_wire_body, 'UTF8'::name)), 'hex'::text)",
      name: "message_deliveries_wire_digest_matches",
      validate: false
    validate_check_constraint :message_deliveries, name: "message_deliveries_wire_digest_matches"
  end
end

# frozen_string_literal: true

class DropLegacyWireDigestConstraint < ActiveRecord::Migration[8.1]
  def up
    remove_check_constraint :message_deliveries, name: "message_deliveries_wire_digest_matches"
  end

  def down
    if select_value(<<~SQL.squish)
      SELECT 1 FROM message_deliveries
      WHERE encrypted_outbound_wire_body IS NOT NULL
      LIMIT 1
    SQL
      raise ActiveRecord::IrreversibleMigration,
        "Reconcile or purge encrypted wire message deliveries before restoring message_deliveries_wire_digest_matches"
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

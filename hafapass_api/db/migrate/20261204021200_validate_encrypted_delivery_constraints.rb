# frozen_string_literal: true

class ValidateEncryptedDeliveryConstraints < ActiveRecord::Migration[8.1]
  def up
    validate_check_constraint :message_deliveries, name: "message_deliveries_content_replay_block_consistency"
    validate_check_constraint :message_deliveries, name: "message_deliveries_dual_wire_digest_valid"
    validate_check_constraint :message_deliveries, name: "message_deliveries_single_content_format"
  end

  def down
    # Validation adds no schema objects. The preceding migration removes these checks.
  end
end

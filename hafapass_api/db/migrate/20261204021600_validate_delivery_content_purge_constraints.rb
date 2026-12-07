# frozen_string_literal: true

class ValidateDeliveryContentPurgeConstraints < ActiveRecord::Migration[8.1]
  def up
    validate_check_constraint :message_deliveries, name: "message_deliveries_content_purge_requires_finalized"
    validate_check_constraint :message_deliveries, name: "message_deliveries_content_purge_clears_content"
  end

  def down
    # Validation adds no schema objects. The preceding migration removes these checks.
  end
end

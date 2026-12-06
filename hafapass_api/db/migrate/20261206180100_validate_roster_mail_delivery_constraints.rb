# frozen_string_literal: true

class ValidateRosterMailDeliveryConstraints < ActiveRecord::Migration[8.1]
  def up
    validate_foreign_key :message_deliveries, column: :roster_participant_ticket_id
    validate_foreign_key :message_deliveries, column: :supersedes_message_delivery_id
    validate_foreign_key :roster_participant_tickets, column: :confirmation_released_by_id
    validate_foreign_key :roster_participant_tickets, column: :last_corrected_by_id
    validate_foreign_key :roster_participant_tickets, column: :active_message_delivery_id

    validate_check_constraint :message_deliveries, name: "message_deliveries_delivery_lane_valid"
    validate_check_constraint :message_deliveries, name: "message_deliveries_no_self_supersede"
    validate_check_constraint :message_deliveries, name: "message_deliveries_superseded_consistency"
  end

  def down
    # Validation adds no schema objects; the preceding migration removes constraints and keys.
  end
end

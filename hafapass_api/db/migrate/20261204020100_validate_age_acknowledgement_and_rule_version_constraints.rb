# frozen_string_literal: true

class ValidateAgeAcknowledgementAndRuleVersionConstraints < ActiveRecord::Migration[8.1]
  def up
    validate_check_constraint :orders, name: "orders_age_acknowledgement_status_valid"
    validate_check_constraint :orders, name: "orders_age_acknowledged_at_consistency"
    validate_check_constraint :orders, name: "orders_age_acknowledgement_scope_is_array"
    validate_check_constraint :events, name: "events_age_rule_version_positive"
  end

  def down
    # Validation adds no schema objects. The preceding migrations remove the checks.
  end
end

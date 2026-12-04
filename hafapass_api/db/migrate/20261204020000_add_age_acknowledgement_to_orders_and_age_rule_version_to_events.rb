# frozen_string_literal: true

class AddAgeAcknowledgementToOrdersAndAgeRuleVersionToEvents < ActiveRecord::Migration[8.1]
  def change
    add_column :orders, :age_acknowledgement_status, :string, limit: 32
    add_column :orders, :age_acknowledged_at, :datetime
    add_column :orders, :age_acknowledgement_scope, :jsonb, default: [], null: false

    add_check_constraint :orders,
      "age_acknowledgement_status IS NULL OR age_acknowledgement_status IN ('acknowledged', 'not_collected', 'exempt')",
      name: "orders_age_acknowledgement_status_valid",
      validate: false
    add_check_constraint :orders,
      "(age_acknowledgement_status IS NOT DISTINCT FROM 'acknowledged' AND age_acknowledged_at IS NOT NULL) OR " \
      "(age_acknowledgement_status IS DISTINCT FROM 'acknowledged' AND age_acknowledged_at IS NULL)",
      name: "orders_age_acknowledged_at_consistency",
      validate: false
    add_check_constraint :orders,
      "jsonb_typeof(age_acknowledgement_scope) = 'array'",
      name: "orders_age_acknowledgement_scope_is_array",
      validate: false

    add_column :events, :age_rule_version, :integer, default: 1, null: false
    add_check_constraint :events,
      "age_rule_version > 0",
      name: "events_age_rule_version_positive",
      validate: false
  end
end

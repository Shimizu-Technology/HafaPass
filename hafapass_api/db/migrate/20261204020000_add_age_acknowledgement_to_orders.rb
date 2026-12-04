# frozen_string_literal: true

class AddAgeAcknowledgementToOrders < ActiveRecord::Migration[8.1]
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
  end
end

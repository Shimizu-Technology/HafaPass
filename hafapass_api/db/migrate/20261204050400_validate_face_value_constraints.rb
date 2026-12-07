# frozen_string_literal: true

class ValidateFaceValueConstraints < ActiveRecord::Migration[8.1]
  def up
    validate_check_constraint :order_items, name: "order_items_face_value_nonnegative"
    validate_check_constraint :tickets, name: "tickets_face_value_nonnegative"
  end

  def down
    # Validation adds no schema objects. The preceding migration removes the checks.
  end
end

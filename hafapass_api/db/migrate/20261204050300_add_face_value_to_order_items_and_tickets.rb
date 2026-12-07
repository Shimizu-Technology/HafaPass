# frozen_string_literal: true

class AddFaceValueToOrderItemsAndTickets < ActiveRecord::Migration[8.1]
  def up
    # Avoid pausing checkout behind queued exclusive locks on hot ledger tables.
    safety_assured { execute "LOCK TABLE order_items, tickets IN ACCESS EXCLUSIVE MODE NOWAIT" }
    add_column :order_items, :face_value_cents, :integer
    add_column :tickets, :face_value_cents, :integer
    add_check_constraint :order_items, "face_value_cents IS NULL OR face_value_cents >= 0",
      name: "order_items_face_value_nonnegative", validate: false
    add_check_constraint :tickets, "face_value_cents IS NULL OR face_value_cents >= 0",
      name: "tickets_face_value_nonnegative", validate: false
  end

  def down
    safety_assured { execute "LOCK TABLE order_items, tickets IN ACCESS EXCLUSIVE MODE NOWAIT" }
    remove_check_constraint :tickets, name: "tickets_face_value_nonnegative"
    remove_check_constraint :order_items, name: "order_items_face_value_nonnegative"
    safety_assured do
      remove_column :tickets, :face_value_cents
      remove_column :order_items, :face_value_cents
    end
  end
end

# frozen_string_literal: true

class AddTicketTypeRegistrationKind < ActiveRecord::Migration[8.1]
  def change
    reversible do |dir|
      dir.up { safety_assured { execute "SET LOCAL lock_timeout = '2s'" } }
    end
    add_column :ticket_types, :kind, :string, limit: 32, default: "admission", null: false
    add_column :ticket_types, :first_stock_reserved_at, :timestamptz
    # Explicit text operands keep the PostgreSQL constraint dump round-trip stable.
    add_check_constraint :ticket_types, "kind::text = ANY (ARRAY['admission'::text, 'registration'::text])",
      name: "ticket_types_kind_valid", validate: false
  end
end

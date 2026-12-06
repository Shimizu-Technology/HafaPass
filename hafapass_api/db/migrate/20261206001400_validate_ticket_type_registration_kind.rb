# frozen_string_literal: true

class ValidateTicketTypeRegistrationKind < ActiveRecord::Migration[8.1]
  def up
    safety_assured { execute "SET LOCAL lock_timeout = '2s'" }
    validate_check_constraint :ticket_types, name: "ticket_types_kind_valid"
  end

  def down
    # The expansion migration owns the constraint.
  end
end

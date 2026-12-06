# frozen_string_literal: true

class ValidateEventRegistrationExternalId < ActiveRecord::Migration[8.1]
  def up
    safety_assured { execute "SET LOCAL lock_timeout = '2s'" }
    validate_check_constraint :events, name: "events_external_id_nonblank"
  end

  def down
    # The expansion migration owns the constraint.
  end
end

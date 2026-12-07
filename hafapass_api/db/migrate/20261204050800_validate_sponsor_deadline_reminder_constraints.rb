# frozen_string_literal: true

class ValidateSponsorDeadlineReminderConstraints < ActiveRecord::Migration[8.1]
  def up
    validate_foreign_key :message_deliveries, :sponsor_packages
    validate_check_constraint :message_deliveries, name: "message_deliveries_subject_present_sponsor_package"
  end

  def down
    # Validation adds no schema objects. The subject migration removes this check and FK.
  end
end

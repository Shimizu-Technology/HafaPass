# frozen_string_literal: true

# p1.07 validates the NOT VALID check constraints and foreign keys from 032000
# after the concurrent indexes land. This runs in a short transaction and never
# blocks a live writer behind an ACCESS EXCLUSIVE schema lock.
class ValidateOfflineCashPackHandoffAndCutoffs < ActiveRecord::Migration[8.1]
  def up
    validate_check_constraint :offline_cash_packs,
      name: "offline_cash_packs_handoff_shape_valid"
    validate_check_constraint :age_rule_cutoffs,
      name: "age_rule_cutoffs_shape_valid"
    validate_foreign_key :age_rule_cutoffs, :events, column: :admission_event_id
    validate_foreign_key :age_rule_cutoffs, :ticket_types, column: :selling_ticket_type_id
  end

  def down
    # Validated checks remain in place for the earlier expansion to roll back
    # cleanly; removing them belongs to 032000's down path.
  end
end

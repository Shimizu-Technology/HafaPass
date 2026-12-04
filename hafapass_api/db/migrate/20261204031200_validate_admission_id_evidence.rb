# frozen_string_literal: true

class ValidateAdmissionIdEvidence < ActiveRecord::Migration[8.1]
  def up
    validate_check_constraint :admission_actions, name: "admission_actions_kind_valid_id_evidence"
    validate_check_constraint :admission_actions, name: "admission_actions_id_evidence_valid"
  end

  def down
    # Validated checks can remain in place until the expansion is reverted.
  end
end

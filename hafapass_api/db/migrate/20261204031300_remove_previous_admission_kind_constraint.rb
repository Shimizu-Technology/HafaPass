# frozen_string_literal: true

require_relative "20261204031000_add_admission_id_evidence"

class RemovePreviousAdmissionKindConstraint < ActiveRecord::Migration[8.1]
  def up
    remove_check_constraint :admission_actions, name: "admission_actions_kind_valid_re_entry"
  end

  def down
    AddAdmissionIdEvidence.new.require_unused_expansion!

    add_check_constraint :admission_actions, "kind IN (0, 1, 2, 3)",
      name: "admission_actions_kind_valid_re_entry", validate: false
    validate_check_constraint :admission_actions, name: "admission_actions_kind_valid_re_entry"
  end
end

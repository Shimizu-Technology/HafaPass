# frozen_string_literal: true

class RemovePreviousAdmissionKindConstraint < ActiveRecord::Migration[8.1]
  def up
    remove_check_constraint :admission_actions, name: "admission_actions_kind_valid_re_entry"
  end

  def down
    if select_value("SELECT 1 FROM admission_actions WHERE kind = 4 LIMIT 1")
      raise ActiveRecord::IrreversibleMigration, "ID denial history requires the expanded admission kind check"
    end

    add_check_constraint :admission_actions, "kind IN (0, 1, 2, 3)",
      name: "admission_actions_kind_valid_re_entry", validate: false
  end
end

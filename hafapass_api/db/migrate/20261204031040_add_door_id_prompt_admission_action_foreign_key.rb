# frozen_string_literal: true

class AddDoorIdPromptAdmissionActionForeignKey < ActiveRecord::Migration[8.1]
  def up
    add_foreign_key :door_id_prompts, :admission_actions, validate: false, if_not_exists: true
  end

  def down
    remove_foreign_key :door_id_prompts, :admission_actions, if_exists: true
  end
end

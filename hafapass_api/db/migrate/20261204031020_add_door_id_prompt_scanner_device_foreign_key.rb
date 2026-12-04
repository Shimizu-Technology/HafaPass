# frozen_string_literal: true

class AddDoorIdPromptScannerDeviceForeignKey < ActiveRecord::Migration[8.1]
  def up
    add_foreign_key :door_id_prompts, :scanner_devices, validate: false, if_not_exists: true
  end

  def down
    remove_foreign_key :door_id_prompts, :scanner_devices, if_exists: true
  end
end

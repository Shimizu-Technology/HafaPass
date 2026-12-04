# frozen_string_literal: true

class AddAgeRuleVersionToEvents < ActiveRecord::Migration[8.1]
  def change
    add_column :events, :age_rule_version, :integer, default: 1, null: false
    add_check_constraint :events,
      "age_rule_version > 0",
      name: "events_age_rule_version_positive",
      validate: false
  end
end

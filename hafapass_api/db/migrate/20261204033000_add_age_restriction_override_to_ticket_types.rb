# frozen_string_literal: true

class AddAgeRestrictionOverrideToTicketTypes < ActiveRecord::Migration[8.1]
  def change
    add_column :ticket_types, :age_restriction_override, :integer, null: true

    reversible do |dir|
      dir.up do
        safety_assured do
          execute <<~SQL
            ALTER TABLE ticket_types
              ADD CONSTRAINT ticket_types_age_restriction_override_valid
              CHECK (age_restriction_override IS NULL OR age_restriction_override IN (1, 2))
              NOT VALID;
          SQL
        end
      end

      dir.down do
        safety_assured do
          execute <<~SQL
            ALTER TABLE ticket_types
              DROP CONSTRAINT IF EXISTS ticket_types_age_restriction_override_valid;
          SQL
        end
      end
    end
  end
end

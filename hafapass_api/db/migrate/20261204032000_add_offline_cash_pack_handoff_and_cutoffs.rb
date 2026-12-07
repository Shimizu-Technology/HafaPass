# frozen_string_literal: true

# p1.07 expands offline cash packs with the handoff seal and records the age
# rule cutoff history that the shared pack fence and classifier consult. DDL
# runs in two transactions so a long event lock is not held while the parent
# foreign keys install. Check constraints land NOT VALID here; 032200 validates
# them after 032100's concurrent index.
class AddOfflineCashPackHandoffAndCutoffs < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  PACK_SHAPE = <<~SQL.squish
    (pack_version >= 1)
    AND (
      (handoff_confirmed_at IS NULL AND handoff_journal_digest IS NULL AND handoff_journal_entries IS NULL)
      OR (
        handoff_confirmed_at IS NOT NULL
        AND handoff_journal_digest IS NOT NULL
        AND handoff_journal_digest ~ '^[0-9a-f]{64}$'
        AND handoff_journal_entries IS NOT NULL
        AND jsonb_typeof(handoff_journal_entries) = 'array'
        AND jsonb_array_length(handoff_journal_entries) <= 10000
      )
    )
  SQL

  CUTOFF_VALID = <<~SQL.squish
    revision > 0
    AND previous_min_age IN (0, 18, 21)
    AND current_min_age IN (0, 18, 21)
    AND provenance IN ('locked_edit', 'historical_evidence', 'preexisting_unknown')
    AND (
      (provenance = 'preexisting_unknown' AND effective_at IS NULL AND current_min_age > 0)
      OR (provenance <> 'preexisting_unknown' AND effective_at IS NOT NULL AND previous_min_age <> current_min_age)
    )
  SQL

  def up
    transaction { add_pack_handoff_columns }
    transaction { create_age_rule_cutoffs }
  end

  def down
    transaction do
      drop_table :age_rule_cutoffs, if_exists: true
    end
    transaction do
      remove_check_constraint :offline_cash_packs, name: "offline_cash_packs_handoff_shape_valid", if_exists: true
      safety_assured do
        remove_columns :offline_cash_packs, :pack_version, :handoff_confirmed_at,
          :handoff_journal_digest, :handoff_journal_entries
      end
    end
  end

  private

  def add_pack_handoff_columns
    add_column :offline_cash_packs, :pack_version, :integer, default: 1, null: false, if_not_exists: true
    add_column :offline_cash_packs, :handoff_confirmed_at, :datetime, if_not_exists: true
    add_column :offline_cash_packs, :handoff_journal_digest, :string, limit: 64, if_not_exists: true
    add_column :offline_cash_packs, :handoff_journal_entries, :jsonb, if_not_exists: true
    add_check_constraint :offline_cash_packs, PACK_SHAPE,
      name: "offline_cash_packs_handoff_shape_valid", validate: false, if_not_exists: true
  end

  def create_age_rule_cutoffs
    create_table :age_rule_cutoffs, if_not_exists: true do |t|
      t.bigint :admission_event_id, null: false
      t.bigint :selling_ticket_type_id, null: false
      t.integer :revision, null: false
      t.integer :previous_min_age, null: false
      t.integer :current_min_age, null: false
      t.datetime :effective_at
      t.datetime :observed_at, null: false
      t.string :provenance, limit: 40, null: false
      t.timestamps
      t.index %i[admission_event_id selling_ticket_type_id revision], unique: true,
        name: "index_age_rule_cutoffs_on_pair_revision"
      t.check_constraint CUTOFF_VALID, name: "age_rule_cutoffs_shape_valid", validate: false
    end
    add_foreign_key :age_rule_cutoffs, :events, column: :admission_event_id,
      on_delete: :restrict, validate: false
    add_foreign_key :age_rule_cutoffs, :ticket_types, column: :selling_ticket_type_id,
      on_delete: :restrict, validate: false
  end
end

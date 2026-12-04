# frozen_string_literal: true

class AddAdmissionIdEvidence < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def up
    # Parent FKs are installed one per transaction in 31010–31040.
    transaction { create_prompts } unless table_exists?(:door_id_prompts)
    transaction { add_action_evidence }
  end

  def down
    transaction do
      require_unused_expansion!
      drop_table :door_id_prompts, if_exists: true
      remove_check_constraint :admission_actions, name: "admission_actions_id_evidence_valid", if_exists: true
      remove_check_constraint :admission_actions, name: "admission_actions_kind_valid_id_evidence", if_exists: true
      safety_assured do
        remove_columns :admission_actions, :id_check_outcome, :id_check_min_age, :id_check_rule_version, :id_check_service_day
      end
    end
  end

  # The release runbook quiesces writers for the entire rollback. Fence both
  # tables before reading them so an in-flight writer cannot pass the guard.
  def require_unused_expansion!
    safety_assured do
      execute "LOCK TABLE door_id_prompts, admission_actions IN ACCESS EXCLUSIVE MODE NOWAIT"
    end
    if select_value(<<~SQL)
      SELECT EXISTS (SELECT 1 FROM door_id_prompts) OR EXISTS (
        SELECT 1 FROM admission_actions
        WHERE id_check_outcome IS NOT NULL OR metadata ? 'submitted_id_evidence'
      )
    SQL
      raise ActiveRecord::IrreversibleMigration, "Admission ID evidence and issued prompts must be preserved"
    end
  end

  private

  def add_action_evidence
    add_column :admission_actions, :id_check_outcome, :string, limit: 32, if_not_exists: true
    add_column :admission_actions, :id_check_min_age, :integer, if_not_exists: true
    add_column :admission_actions, :id_check_rule_version, :integer, if_not_exists: true
    add_column :admission_actions, :id_check_service_day, :date, if_not_exists: true
    add_check_constraint :admission_actions, "kind IN (0, 1, 2, 3, 4)",
      name: "admission_actions_kind_valid_id_evidence", validate: false, if_not_exists: true
    add_check_constraint :admission_actions, <<~SQL.squish, name: "admission_actions_id_evidence_valid", validate: false, if_not_exists: true
      (kind <> 4 OR (id_check_outcome IS NOT NULL AND id_check_outcome = 'denied' AND result = 0))
      AND (id_check_outcome IS DISTINCT FROM 'denied' OR kind = 4)
      AND (
        (id_check_outcome IS NULL OR id_check_outcome = 'id_check_not_recorded')
          AND id_check_min_age IS NULL AND id_check_rule_version IS NULL AND id_check_service_day IS NULL
        OR id_check_outcome IS NOT NULL AND id_check_outcome::text =
          ANY (ARRAY['ok'::varchar::text, 'denied'::varchar::text, 'legacy_verify'::varchar::text])
          AND id_check_min_age IS NOT NULL AND id_check_min_age IN (18, 21)
          AND id_check_rule_version IS NOT NULL AND id_check_rule_version > 0
          AND id_check_service_day IS NOT NULL
          AND (retention_anonymized_at IS NOT NULL OR (credential_hash IS NOT NULL AND credential_hash ~ '^[0-9a-f]{64}$'))
      )
    SQL
  end

  def create_prompts
    create_table :door_id_prompts, if_not_exists: true do |t|
      t.references :event, null: false
      t.references :scanner_device, null: false
      t.references :ticket, null: false
      t.references :admission_action, index: { unique: true }
      t.string :credential_hash, limit: 64, null: false
      t.integer :rule_version, null: false
      t.integer :min_age, null: false
      t.date :service_day, null: false
      t.datetime :issued_at, null: false
      t.datetime :expires_at, null: false
      t.datetime :consumed_at
      t.datetime :retired_at
      t.datetime :previous_prompt_ended_at
      t.index %i[scanner_device_id ticket_id credential_hash rule_version service_day], unique: true,
        where: "consumed_at IS NULL AND retired_at IS NULL", name: "index_door_id_prompts_on_unconsumed_scope"
      t.index :expires_at
      t.check_constraint "min_age IN (18, 21) AND rule_version > 0 AND credential_hash ~ '^[0-9a-f]{64}$'",
        name: "door_id_prompts_scope_valid"
      t.check_constraint <<~SQL.squish, name: "door_id_prompts_lifetime_valid"
        issued_at < expires_at AND expires_at <= issued_at + interval '10 minutes'
        AND (retired_at IS NULL OR (issued_at <= retired_at AND consumed_at IS NULL))
        AND (previous_prompt_ended_at IS NULL OR previous_prompt_ended_at <= issued_at)
        AND ((consumed_at IS NULL AND admission_action_id IS NULL)
          OR (consumed_at IS NOT NULL AND admission_action_id IS NOT NULL
            AND issued_at <= consumed_at AND consumed_at < expires_at))
      SQL
    end
  end
end

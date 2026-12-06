# frozen_string_literal: true

class CreateRosterIssuanceTables < ActiveRecord::Migration[8.1]
  def up
    lock_referenced_tables!("SHARE ROW EXCLUSIVE")

    create_table :roster_event_configurations do |t|
      t.references :organization, null: false, foreign_key: { on_delete: :restrict }
      t.references :event, null: false, foreign_key: { on_delete: :restrict }, index: { unique: true }
      t.references :ticket_type, null: false, foreign_key: { on_delete: :restrict }, index: { unique: true }
      t.references :bulk_inventory_allocation, null: false, foreign_key: { to_table: :inventory_allocations, on_delete: :restrict },
        index: { unique: true, name: "index_roster_event_configs_on_bulk_allocation" }
      t.references :late_inventory_allocation, null: false, foreign_key: { to_table: :inventory_allocations, on_delete: :restrict },
        index: { unique: true, name: "index_roster_event_configs_on_late_allocation" }
      t.references :configured_by, null: false, foreign_key: { to_table: :users, on_delete: :restrict }

      t.datetime :issuance_cutoff_at
      t.datetime :paused_at
      t.string :pause_reason

      t.timestamps

      t.check_constraint "bulk_inventory_allocation_id <> late_inventory_allocation_id",
        name: "roster_event_configs_distinct_holds"
    end

    create_table :roster_participants do |t|
      t.references :organization, null: false, foreign_key: { on_delete: :restrict }
      t.references :event, null: false, foreign_key: { on_delete: :restrict }
      t.references :active_order, foreign_key: { to_table: :orders, on_delete: :restrict }, index: false
      t.references :active_ticket, foreign_key: { to_table: :tickets, on_delete: :restrict }, index: false
      t.references :erased_by_privacy_request, foreign_key: { to_table: :privacy_requests, on_delete: :restrict }, index: false

      t.text :display_name
      t.text :academy
      t.text :division
      t.text :asjjf_member_id
      t.text :asjjf_gi_registration_number
      t.text :asjjf_no_gi_registration_number
      t.text :contact_email
      t.string :contact_hold_state, null: false, default: "absent"
      t.string :contact_hold_digest, limit: 64
      t.string :email_delivery_intent, null: false, default: "held"
      t.string :issuance_status, null: false, default: "issued"
      t.string :source_channel, null: false
      t.datetime :admitted_at
      t.datetime :erased_at
      t.datetime :retention_anonymized_at

      t.timestamps

      t.check_constraint "contact_hold_state::text = ANY (ARRAY['unknown'::character varying::text, 'absent'::character varying::text, 'present'::character varying::text, 'suppressed'::character varying::text])",
        name: "roster_participants_contact_hold_state_valid"
      t.check_constraint "contact_hold_digest IS NULL OR char_length(contact_hold_digest) = 64",
        name: "roster_participants_contact_hold_digest_length"
      t.check_constraint "email_delivery_intent::text = ANY (ARRAY['held'::character varying::text, 'no_email'::character varying::text, 'erased'::character varying::text])",
        name: "roster_participants_email_delivery_intent_valid"
      t.check_constraint "issuance_status::text = ANY (ARRAY['issued'::character varying::text, 'voided'::character varying::text, 'erased'::character varying::text])",
        name: "roster_participants_issuance_status_valid"
      t.check_constraint "source_channel::text = ANY (ARRAY['bulk_import'::character varying::text, 'manual_pre_event'::character varying::text, 'manual_door'::character varying::text])",
        name: "roster_participants_source_channel_valid"
    end

    add_index :roster_participants, [:event_id, :issuance_status],
      name: "index_roster_participants_on_event_and_status"
    add_index :roster_participants, :active_order_id,
      unique: true, where: "active_order_id IS NOT NULL",
      name: "index_roster_participants_on_active_order_unique"
    add_index :roster_participants, :active_ticket_id,
      unique: true, where: "active_ticket_id IS NOT NULL",
      name: "index_roster_participants_on_active_ticket_unique"
    add_index :roster_participants, :created_at,
      where: "retention_anonymized_at IS NULL",
      name: "index_roster_participants_on_retention_unarchived"

    create_table :roster_participant_aliases do |t|
      t.references :organization, null: false, foreign_key: { on_delete: :restrict }
      t.references :event, null: false, foreign_key: { on_delete: :restrict }, index: false
      t.references :roster_participant, null: false, foreign_key: { on_delete: :restrict }, index: false

      t.string :alias_kind, null: false
      t.string :source_scope
      t.string :alias_digest, limit: 64, null: false
      t.boolean :active, null: false, default: true

      t.timestamps

      t.check_constraint "alias_kind::text = ANY (ARRAY['member_id'::character varying::text, 'registration_number'::character varying::text])",
        name: "roster_participant_aliases_kind_valid"
      t.check_constraint "(alias_kind::text = 'member_id'::text AND source_scope IS NULL) OR (alias_kind::text = 'registration_number'::text AND source_scope::text = ANY (ARRAY['gi'::character varying::text, 'no_gi'::character varying::text]))",
        name: "roster_participant_aliases_scope_consistent"
      t.check_constraint "char_length(alias_digest) = 64",
        name: "roster_participant_aliases_digest_length"
    end

    add_index :roster_participant_aliases, [:event_id, :alias_digest],
      unique: true,
      where: "alias_kind = 'member_id' AND active = TRUE",
      name: "index_roster_aliases_unique_member_id"
    add_index :roster_participant_aliases, [:event_id, :source_scope, :alias_digest],
      unique: true,
      where: "alias_kind = 'registration_number' AND active = TRUE",
      name: "index_roster_aliases_unique_reg_number"
    add_index :roster_participant_aliases, :roster_participant_id,
      unique: true,
      where: "alias_kind = 'member_id' AND active = TRUE",
      name: "index_roster_aliases_one_member_per_participant"
    add_index :roster_participant_aliases, [:roster_participant_id, :source_scope],
      unique: true,
      where: "alias_kind = 'registration_number' AND active = TRUE",
      name: "index_roster_aliases_one_reg_per_participant_scope"

    create_table :roster_commit_runs do |t|
      t.references :organization, null: false, foreign_key: { on_delete: :restrict }
      t.references :event, null: false, foreign_key: { on_delete: :restrict }, index: false
      t.references :roster_import_preview, foreign_key: { on_delete: :nullify }
      t.references :roster_event_configuration, null: false, foreign_key: { on_delete: :restrict }
      t.references :inventory_allocation, null: false, foreign_key: { on_delete: :restrict }
      t.references :initiated_by, null: false, foreign_key: { to_table: :users, on_delete: :restrict }

      t.string :idempotency_key_digest, limit: 64, null: false
      t.string :request_digest, limit: 64, null: false
      t.integer :preview_revision, null: false
      t.string :status, null: false, default: "queued"
      t.string :lease_token, limit: 64
      t.bigint :lease_epoch, null: false, default: 0
      t.datetime :lease_expires_at
      t.datetime :last_heartbeat_at

      t.integer :total_eligible_rows, null: false, default: 0
      t.integer :processed_count, null: false, default: 0
      t.integer :issued_count, null: false, default: 0
      t.integer :already_issued_count, null: false, default: 0
      t.integer :skipped_count, null: false, default: 0
      t.integer :failed_count, null: false, default: 0
      t.integer :held_confirmation_count, null: false, default: 0
      t.integer :no_email_count, null: false, default: 0
      t.integer :last_processed_row_number, null: false, default: 0

      t.string :pause_reason
      t.string :failure_code
      t.string :failure_message
      t.datetime :started_at
      t.datetime :paused_at
      t.datetime :completed_at
      t.jsonb :metrics, null: false, default: {}

      t.timestamps

      t.check_constraint "status::text = ANY (ARRAY['queued'::character varying::text, 'running'::character varying::text, 'paused_stock'::character varying::text, 'paused_operator'::character varying::text, 'completed'::character varying::text, 'failed'::character varying::text, 'cancelled'::character varying::text, 'expired'::character varying::text])",
        name: "roster_commit_runs_status_valid"
      t.check_constraint "char_length(idempotency_key_digest) = 64",
        name: "roster_commit_runs_key_digest_length"
      t.check_constraint "char_length(request_digest) = 64",
        name: "roster_commit_runs_request_digest_length"
      t.check_constraint "preview_revision >= 1", name: "roster_commit_runs_preview_revision_positive"
      t.check_constraint "lease_epoch >= 0", name: "roster_commit_runs_lease_epoch_nonnegative"
      t.check_constraint "total_eligible_rows >= 0 AND processed_count >= 0 AND issued_count >= 0 AND already_issued_count >= 0 AND skipped_count >= 0 AND failed_count >= 0 AND held_confirmation_count >= 0 AND no_email_count >= 0 AND last_processed_row_number >= 0",
        name: "roster_commit_runs_counts_nonnegative"
    end

    add_index :roster_commit_runs, [:event_id, :idempotency_key_digest],
      unique: true,
      name: "index_roster_commit_runs_on_event_and_key"
    add_index :roster_commit_runs, :event_id,
      unique: true,
      where: "status IN ('queued', 'running', 'paused_stock', 'paused_operator')",
      name: "index_roster_commit_runs_one_active_per_event"
    add_index :roster_commit_runs, [:status, :lease_expires_at],
      where: "status IN ('queued', 'running')",
      name: "index_roster_commit_runs_recoverable"

    create_table :roster_commit_run_items do |t|
      t.references :roster_commit_run, null: false, foreign_key: { on_delete: :cascade }, index: false
      t.references :roster_import_row, foreign_key: { on_delete: :nullify }
      t.references :event, null: false, foreign_key: { on_delete: :restrict }
      t.references :roster_participant, foreign_key: { on_delete: :nullify }
      t.references :order, foreign_key: { on_delete: :restrict }
      t.references :ticket, foreign_key: { on_delete: :restrict }

      t.integer :row_number, null: false
      t.string :status, null: false, default: "pending"
      t.string :reason_code
      t.datetime :processed_at

      t.timestamps

      t.check_constraint "row_number >= 1", name: "roster_commit_run_items_row_positive"
      t.check_constraint "status::text = ANY (ARRAY['pending'::character varying::text, 'issued'::character varying::text, 'already_issued'::character varying::text, 'skipped'::character varying::text, 'conflict'::character varying::text, 'failed'::character varying::text])",
        name: "roster_commit_run_items_status_valid"
    end

    add_index :roster_commit_run_items, [:roster_commit_run_id, :row_number],
      unique: true,
      name: "index_roster_commit_run_items_on_run_and_row"
    add_index :roster_commit_run_items, [:roster_commit_run_id, :status, :row_number],
      name: "index_roster_commit_run_items_on_run_status_row"

    create_table :roster_manual_requests do |t|
      t.references :organization, null: false, foreign_key: { on_delete: :restrict }
      t.references :event, null: false, foreign_key: { on_delete: :restrict }, index: false
      t.references :roster_event_configuration, null: false, foreign_key: { on_delete: :restrict }
      t.references :inventory_allocation, null: false, foreign_key: { on_delete: :restrict }
      t.references :requested_by, null: false, foreign_key: { to_table: :users, on_delete: :restrict }
      t.references :roster_participant, foreign_key: { on_delete: :nullify }
      t.references :order, foreign_key: { on_delete: :restrict }
      t.references :ticket, foreign_key: { on_delete: :restrict }

      t.string :channel, null: false
      t.string :idempotency_key_digest, limit: 64, null: false
      t.string :request_digest, limit: 64, null: false
      t.string :status, null: false, default: "pending"
      t.string :lease_token, limit: 64
      t.datetime :lease_expires_at
      t.string :failure_code
      t.string :failure_message
      t.datetime :erased_at

      t.timestamps

      t.check_constraint "channel::text = ANY (ARRAY['pre_event'::character varying::text, 'door'::character varying::text])",
        name: "roster_manual_requests_channel_valid"
      t.check_constraint "status::text = ANY (ARRAY['pending'::character varying::text, 'issued'::character varying::text, 'already_issued'::character varying::text, 'failed'::character varying::text, 'erased'::character varying::text])",
        name: "roster_manual_requests_status_valid"
      t.check_constraint "char_length(idempotency_key_digest) = 64",
        name: "roster_manual_requests_key_digest_length"
      t.check_constraint "char_length(request_digest) = 64",
        name: "roster_manual_requests_request_digest_length"
    end

    add_index :roster_manual_requests, [:event_id, :idempotency_key_digest],
      unique: true,
      name: "index_roster_manual_requests_on_event_and_key"

    create_table :roster_participant_tickets do |t|
      t.references :organization, null: false, foreign_key: { on_delete: :restrict }
      t.references :event, null: false, foreign_key: { on_delete: :restrict }
      t.references :roster_participant, foreign_key: { on_delete: :nullify }, index: false
      t.references :order, null: false, foreign_key: { on_delete: :restrict }, index: { unique: true }
      t.references :ticket, null: false, foreign_key: { on_delete: :restrict }, index: { unique: true }
      t.references :inventory_allocation, null: false, foreign_key: { on_delete: :restrict }
      t.references :roster_commit_run, foreign_key: { on_delete: :nullify }
      t.references :roster_manual_request, foreign_key: { on_delete: :nullify }

      t.string :issuance_kind, null: false
      t.string :email_intent, null: false
      t.string :confirmation_state, null: false, default: "held"
      t.string :status, null: false, default: "active"
      t.datetime :voided_at
      t.datetime :erased_at

      t.timestamps

      t.check_constraint "issuance_kind::text = ANY (ARRAY['bulk_import'::character varying::text, 'manual_pre_event'::character varying::text, 'manual_door'::character varying::text])",
        name: "roster_participant_tickets_issuance_kind_valid"
      t.check_constraint "email_intent::text = ANY (ARRAY['held'::character varying::text, 'no_email'::character varying::text])",
        name: "roster_participant_tickets_email_intent_valid"
      t.check_constraint "confirmation_state::text = ANY (ARRAY['held'::character varying::text, 'no_email'::character varying::text, 'released'::character varying::text, 'erased'::character varying::text])",
        name: "roster_participant_tickets_confirmation_state_valid"
      t.check_constraint "status::text = ANY (ARRAY['active'::character varying::text, 'voided'::character varying::text, 'erased'::character varying::text])",
        name: "roster_participant_tickets_status_valid"
    end

    add_index :roster_participant_tickets, :roster_participant_id,
      unique: true,
      where: "roster_participant_id IS NOT NULL AND status = 'active'",
      name: "index_roster_participant_tickets_one_active_per_participant"

    # Additive, zero-downtime extensions to a1.01 staging tables
    add_column :roster_import_previews, :already_issued_count, :integer, null: false, default: 0
    safety_assured do
      add_check_constraint :roster_import_previews, "already_issued_count >= 0",
        name: "roster_import_previews_already_issued_count_nonnegative",
        validate: false
      validate_check_constraint :roster_import_previews,
        name: "roster_import_previews_already_issued_count_nonnegative"

      add_column :roster_import_rows, :academy, :text
      add_column :roster_import_rows, :division, :text
      add_column :roster_import_rows, :member_id_value, :text
      add_column :roster_import_rows, :registration_number_value, :text
      add_column :roster_import_rows, :matched_participant_id, :bigint

      add_check_constraint :roster_import_rows,
        "outcome::text = ANY (ARRAY['ready'::character varying::text, 'repeated'::character varying::text, 'already_issued'::character varying::text, 'excluded'::character varying::text, 'review'::character varying::text, 'invalid'::character varying::text])",
        name: "roster_import_rows_outcome_valid_v2",
        validate: false
      validate_check_constraint :roster_import_rows, name: "roster_import_rows_outcome_valid_v2"
      remove_check_constraint :roster_import_rows, name: "roster_import_rows_outcome_valid"
    end
  end

  def down
    lock_referenced_tables!("ACCESS EXCLUSIVE")

    safety_assured do
      new_tables = %w[
        roster_participant_tickets
        roster_manual_requests
        roster_commit_run_items
        roster_commit_runs
        roster_participant_aliases
        roster_participants
        roster_event_configurations
      ].select { |tbl| table_exists?(tbl) }

      execute "LOCK TABLE #{new_tables.join(', ')} IN ACCESS EXCLUSIVE MODE NOWAIT" if new_tables.any?
      execute "LOCK TABLE audit_logs IN SHARE MODE NOWAIT" if table_exists?(:audit_logs)
    end

    if unsafe_to_roll_back?
      raise ActiveRecord::IrreversibleMigration,
        "Cannot roll back roster issuance schema after roster configurations, participants, commit runs, manual requests, or roster issuance audit evidence exist."
    end

    safety_assured do
      if check_constraint_exists?(:roster_import_rows, name: "roster_import_rows_outcome_valid_v2")
        add_check_constraint :roster_import_rows,
          "outcome::text = ANY (ARRAY['ready'::character varying::text, 'repeated'::character varying::text, 'excluded'::character varying::text, 'review'::character varying::text, 'invalid'::character varying::text])",
          name: "roster_import_rows_outcome_valid",
          validate: false
        validate_check_constraint :roster_import_rows, name: "roster_import_rows_outcome_valid"
        remove_check_constraint :roster_import_rows, name: "roster_import_rows_outcome_valid_v2"
      end

      remove_column :roster_import_rows, :matched_participant_id if column_exists?(:roster_import_rows, :matched_participant_id)
      remove_column :roster_import_rows, :registration_number_value if column_exists?(:roster_import_rows, :registration_number_value)
      remove_column :roster_import_rows, :member_id_value if column_exists?(:roster_import_rows, :member_id_value)
      remove_column :roster_import_rows, :division if column_exists?(:roster_import_rows, :division)
      remove_column :roster_import_rows, :academy if column_exists?(:roster_import_rows, :academy)

      if check_constraint_exists?(:roster_import_previews, name: "roster_import_previews_already_issued_count_nonnegative")
        remove_check_constraint :roster_import_previews, name: "roster_import_previews_already_issued_count_nonnegative"
      end
      remove_column :roster_import_previews, :already_issued_count if column_exists?(:roster_import_previews, :already_issued_count)
    end

    drop_table :roster_participant_tickets if table_exists?(:roster_participant_tickets)
    drop_table :roster_manual_requests if table_exists?(:roster_manual_requests)
    drop_table :roster_commit_run_items if table_exists?(:roster_commit_run_items)
    drop_table :roster_commit_runs if table_exists?(:roster_commit_runs)
    drop_table :roster_participant_aliases if table_exists?(:roster_participant_aliases)
    drop_table :roster_participants if table_exists?(:roster_participants)
    drop_table :roster_event_configurations if table_exists?(:roster_event_configurations)
  end

  private

  def unsafe_to_roll_back?
    %w[
      roster_participant_tickets
      roster_manual_requests
      roster_commit_run_items
      roster_commit_runs
      roster_participant_aliases
      roster_participants
      roster_event_configurations
    ].each do |tbl|
      return true if table_exists?(tbl) && select_value("SELECT 1 FROM #{tbl} LIMIT 1").present?
    end

    if table_exists?(:roster_import_rows) &&
        select_value("SELECT 1 FROM roster_import_rows WHERE outcome = 'already_issued' OR matched_participant_id IS NOT NULL LIMIT 1").present?
      return true
    end

    if table_exists?(:audit_logs)
      audit_present = select_value(<<~SQL.squish).present?
        SELECT 1 FROM audit_logs
        WHERE action LIKE 'roster_issuance.%'
           OR auditable_type IN (
             'RosterEventConfiguration',
             'RosterParticipant',
             'RosterParticipantAlias',
             'RosterParticipantTicket',
             'RosterCommitRun',
             'RosterManualRequest'
           )
        LIMIT 1
      SQL
      return true if audit_present
    end

    false
  end

  def lock_referenced_tables!(mode)
    # Acquire parent FK locks in docs/LOCKING.md Rank 0 -> 1 -> 2 -> 3 -> 3a -> 5 order
    # with NOWAIT so conflicting live traffic completes cleanly before pre-deploy retries.
    safety_assured do
      execute <<~SQL.squish
        LOCK TABLE
          users,
          organizations,
          events,
          orders,
          tickets,
          ticket_types,
          inventory_allocations,
          privacy_requests,
          roster_import_previews,
          roster_import_rows
        IN #{mode} MODE NOWAIT
      SQL
    end
  end
end

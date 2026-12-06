# frozen_string_literal: true

class CreateRosterImportPreviews < ActiveRecord::Migration[8.1]
  def up
    lock_referenced_tables!("SHARE ROW EXCLUSIVE")

    create_table :roster_import_previews do |t|
      t.references :created_by, null: false, foreign_key: { to_table: :users, on_delete: :restrict }
      t.references :organization, null: false, foreign_key: { on_delete: :restrict }
      t.references :event, null: false, foreign_key: { on_delete: :restrict }

      t.string :source_scope, null: false
      t.string :status, null: false, default: "previewed"
      t.integer :revision, null: false, default: 1

      t.boolean :eligible_only_confirmed, null: false, default: false
      t.boolean :has_status_column, null: false, default: false
      t.string :name_mode, null: false
      t.string :name_order, null: false, default: "given_first"
      t.integer :accepted_status_count, null: false, default: 0

      t.integer :total_rows, null: false, default: 0
      t.integer :ready_count, null: false, default: 0
      t.integer :repeated_count, null: false, default: 0
      t.integer :excluded_count, null: false, default: 0
      t.integer :review_count, null: false, default: 0
      t.integer :invalid_count, null: false, default: 0
      t.integer :no_email_count, null: false, default: 0

      t.datetime :expires_at, null: false
      t.datetime :roster_deadline_at, null: false
      t.datetime :staging_purged_at
      t.datetime :invalidated_at
      t.string :invalidation_reason

      t.timestamps

      t.check_constraint "source_scope::text = ANY (ARRAY['gi'::character varying::text, 'no_gi'::character varying::text])", name: "roster_import_previews_source_scope_valid"
      t.check_constraint "status::text = ANY (ARRAY['previewed'::character varying::text, 'expired'::character varying::text, 'purged'::character varying::text, 'invalidated'::character varying::text])", name: "roster_import_previews_status_valid"
      t.check_constraint "name_mode::text = ANY (ARRAY['full'::character varying::text, 'split'::character varying::text])", name: "roster_import_previews_name_mode_valid"
      t.check_constraint "name_order::text = ANY (ARRAY['given_first'::character varying::text, 'family_first'::character varying::text])", name: "roster_import_previews_name_order_valid"
      t.check_constraint "revision >= 1", name: "roster_import_previews_revision_positive"
      t.check_constraint "accepted_status_count >= 0", name: "roster_import_previews_accepted_status_count_nonnegative"
      t.check_constraint "total_rows >= 0", name: "roster_import_previews_total_rows_nonnegative"
      t.check_constraint "ready_count >= 0", name: "roster_import_previews_ready_count_nonnegative"
      t.check_constraint "repeated_count >= 0", name: "roster_import_previews_repeated_count_nonnegative"
      t.check_constraint "excluded_count >= 0", name: "roster_import_previews_excluded_count_nonnegative"
      t.check_constraint "review_count >= 0", name: "roster_import_previews_review_count_nonnegative"
      t.check_constraint "invalid_count >= 0", name: "roster_import_previews_invalid_count_nonnegative"
      t.check_constraint "no_email_count >= 0", name: "roster_import_previews_no_email_count_nonnegative"
      t.check_constraint "expires_at > created_at", name: "roster_import_previews_expires_after_creation"
      t.check_constraint "roster_deadline_at >= expires_at", name: "roster_import_previews_deadline_not_before_expiry"
    end

    add_index :roster_import_previews, [:event_id, :created_at],
      name: "index_roster_import_previews_on_event_id_and_created_at"
    add_index :roster_import_previews, :expires_at,
      where: "staging_purged_at IS NULL",
      name: "index_roster_import_previews_on_unpurged_expires_at"
    add_index :roster_import_previews, :roster_deadline_at,
      name: "index_roster_import_previews_on_roster_deadline_at"

    create_table :roster_import_rows do |t|
      t.references :roster_import_preview, null: false, foreign_key: { on_delete: :cascade }, index: false
      t.references :event, null: false, foreign_key: { on_delete: :restrict }, index: false

      t.integer :row_number, null: false
      t.string :outcome, null: false
      t.string :reason_code
      t.text :display_name
      t.text :email
      t.string :email_choice, null: false, default: "none"
      t.string :contact_hold_state, null: false, default: "unknown"
      t.string :contact_hold_digest, limit: 64
      t.string :source_scope, null: false
      t.string :member_id_digest, limit: 64
      t.string :registration_number_digest, limit: 64
      t.integer :duplicate_of_row_number

      t.timestamps

      t.check_constraint "row_number >= 1", name: "roster_import_rows_row_number_positive"
      t.check_constraint "outcome::text = ANY (ARRAY['ready'::character varying::text, 'repeated'::character varying::text, 'excluded'::character varying::text, 'review'::character varying::text, 'invalid'::character varying::text])", name: "roster_import_rows_outcome_valid"
      t.check_constraint "email_choice::text = ANY (ARRAY['use_email'::character varying::text, 'issue_without_email'::character varying::text, 'needs_resolution'::character varying::text, 'none'::character varying::text])", name: "roster_import_rows_email_choice_valid"
      t.check_constraint "contact_hold_state::text = ANY (ARRAY['unknown'::character varying::text, 'absent'::character varying::text, 'present'::character varying::text, 'suppressed'::character varying::text])", name: "roster_import_rows_contact_hold_state_valid"
      t.check_constraint "contact_hold_digest IS NULL OR char_length(contact_hold_digest) = 64", name: "roster_import_rows_contact_hold_digest_length"
      t.check_constraint "(contact_hold_state::text = 'suppressed'::text AND contact_hold_digest IS NOT NULL AND email IS NULL) OR (contact_hold_state::text = 'absent'::text AND contact_hold_digest IS NULL AND email IS NULL) OR (contact_hold_state::text = 'present'::text AND contact_hold_digest IS NULL AND email IS NOT NULL) OR (contact_hold_state::text = 'unknown'::text AND contact_hold_digest IS NULL)", name: "roster_import_rows_contact_hold_consistency"
      t.check_constraint "source_scope::text = ANY (ARRAY['gi'::character varying::text, 'no_gi'::character varying::text])", name: "roster_import_rows_source_scope_valid"
      t.check_constraint "member_id_digest IS NULL OR char_length(member_id_digest) = 64", name: "roster_import_rows_member_digest_length"
      t.check_constraint "registration_number_digest IS NULL OR char_length(registration_number_digest) = 64", name: "roster_import_rows_reg_digest_length"
      t.check_constraint "duplicate_of_row_number IS NULL OR duplicate_of_row_number >= 1", name: "roster_import_rows_duplicate_row_positive"
    end

    add_index :roster_import_rows, [:roster_import_preview_id, :row_number],
      unique: true,
      name: "index_roster_import_rows_on_preview_and_row_number"
    add_index :roster_import_rows, [:roster_import_preview_id, :outcome],
      name: "index_roster_import_rows_on_preview_and_outcome"
    add_index :roster_import_rows, [:event_id, :member_id_digest],
      where: "member_id_digest IS NOT NULL",
      name: "index_roster_import_rows_on_event_and_member_digest"
    add_index :roster_import_rows, [:event_id, :source_scope, :registration_number_digest],
      where: "registration_number_digest IS NOT NULL",
      name: "index_roster_import_rows_on_event_source_and_reg_digest"
  end

  def down
    lock_referenced_tables!("ACCESS EXCLUSIVE")

    safety_assured do
      lock_targets = []
      lock_targets << "roster_import_previews" if table_exists?(:roster_import_previews)
      lock_targets << "roster_import_rows" if table_exists?(:roster_import_rows)
      execute "LOCK TABLE #{lock_targets.join(', ')} IN ACCESS EXCLUSIVE MODE NOWAIT" if lock_targets.any?
      execute "LOCK TABLE audit_logs IN SHARE MODE NOWAIT" if table_exists?(:audit_logs)
    end

    if unsafe_to_roll_back?
      raise ActiveRecord::IrreversibleMigration,
        "Cannot roll back roster import schema after roster previews, staged rows, or roster lifecycle audit evidence exist (dropping tables would destroy retained records or reuse audited IDs on re-migration)."
    end

    drop_table :roster_import_rows if table_exists?(:roster_import_rows)
    drop_table :roster_import_previews if table_exists?(:roster_import_previews)
  end

  private

  def unsafe_to_roll_back?
    return true if table_exists?(:roster_import_rows) && select_value("SELECT 1 FROM roster_import_rows LIMIT 1").present?
    return true if table_exists?(:roster_import_previews) && select_value("SELECT 1 FROM roster_import_previews LIMIT 1").present?

    if table_exists?(:audit_logs)
      audit_present = select_value(<<~SQL.squish).present?
        SELECT 1 FROM audit_logs
        WHERE action LIKE 'roster_import.%'
           OR auditable_type IN ('RosterImportPreview', 'RosterImportRow')
        LIMIT 1
      SQL
      return true if audit_present
    end

    false
  end

  def lock_referenced_tables!(mode)
    # Acquire parent FK locks in docs/LOCKING.md Rank 0 -> 1 -> 2 order
    # (users -> organizations -> events) with NOWAIT so conflicting live traffic
    # (checkout, admissions, staff) completes cleanly before pre-deploy retries,
    # and child trigger addition/removal never inverts parent lock order.
    safety_assured do
      execute "LOCK TABLE users, organizations, events IN #{mode} MODE NOWAIT"
    end
  end
end

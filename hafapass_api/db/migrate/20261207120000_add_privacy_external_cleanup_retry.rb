# frozen_string_literal: true

class AddPrivacyExternalCleanupRetry < ActiveRecord::Migration[8.1]
  def up
    add_column :privacy_requests, :external_cleanup_review_at, :datetime
    add_column :privacy_requests, :external_cleanup_lease_token, :string, limit: 64
    add_column :privacy_requests, :external_cleanup_lease_expires_at, :datetime

    add_check_constraint :privacy_requests,
      "(external_cleanup_lease_token IS NULL AND external_cleanup_lease_expires_at IS NULL) OR " \
      "(external_cleanup_lease_token IS NOT NULL AND external_cleanup_lease_token::text <> ''::text AND external_cleanup_lease_expires_at IS NOT NULL)",
      name: "privacy_requests_external_cleanup_lease_consistency",
      validate: false

    create_table :privacy_external_cleanup_targets do |t|
      t.bigint :privacy_request_id, null: false
      t.string :target_kind, limit: 32, null: false
      t.string :target_slot, limit: 64, null: false
      t.string :status, limit: 32, default: "pending", null: false
      t.text :encrypted_reference
      t.text :encrypted_hold_scope
      t.integer :attempt_count, default: 0, null: false
      t.datetime :last_attempted_at
      t.string :last_outcome_code, limit: 64
      t.datetime :settled_at
      t.timestamps
    end

    add_foreign_key :privacy_external_cleanup_targets, :privacy_requests, on_delete: :restrict, validate: false

    add_check_constraint :privacy_external_cleanup_targets,
      "target_kind::text = ANY (ARRAY['clerk_user'::text, 's3_upload'::text])",
      name: "privacy_external_cleanup_targets_kind_valid",
      validate: false

    add_check_constraint :privacy_external_cleanup_targets,
      "status::text = ANY (ARRAY['pending'::text, 'failed'::text, 'uncertain'::text, 'held'::text, 'settled'::text])",
      name: "privacy_external_cleanup_targets_status_valid",
      validate: false

    add_check_constraint :privacy_external_cleanup_targets,
      "attempt_count >= 0",
      name: "privacy_external_cleanup_targets_attempt_count_non_negative",
      validate: false

    add_check_constraint :privacy_external_cleanup_targets,
      "(status::text = 'settled'::text AND encrypted_reference IS NULL AND encrypted_hold_scope IS NULL AND settled_at IS NOT NULL) OR " \
      "(status::text <> 'settled'::text AND encrypted_reference IS NOT NULL AND encrypted_reference <> '' AND " \
      "encrypted_hold_scope IS NOT NULL AND encrypted_hold_scope <> '' AND settled_at IS NULL)",
      name: "privacy_external_cleanup_targets_reference_consistency",
      validate: false
  end

  def down
    safety_assured { execute "LOCK TABLE privacy_external_cleanup_targets, privacy_requests IN ACCESS EXCLUSIVE MODE" }
    if select_value(<<~SQL.squish)
      SELECT 1 FROM privacy_external_cleanup_targets
      WHERE status <> 'settled'
         OR encrypted_reference IS NOT NULL
         OR encrypted_hold_scope IS NOT NULL
      LIMIT 1
    SQL
      raise ActiveRecord::IrreversibleMigration,
        "Settle or reconcile unresolved external cleanup targets before removing external cleanup retry schema"
    end

    drop_table :privacy_external_cleanup_targets

    remove_check_constraint :privacy_requests, name: "privacy_requests_external_cleanup_lease_consistency"

    safety_assured do
      remove_column :privacy_requests, :external_cleanup_lease_expires_at
      remove_column :privacy_requests, :external_cleanup_lease_token
      remove_column :privacy_requests, :external_cleanup_review_at
    end
  end
end

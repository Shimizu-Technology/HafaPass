# frozen_string_literal: true

# Additive tables for one-tap volunteer scanner invite links and their
# event-scoped grant redemptions. Rolling-deploy safe: existing code ignores
# both tables. Redemptions grant event-level :scan authority on their own
# without creating or mutating organization memberships or event staff
# assignments.
class CreateEventScannerInviteLinks < ActiveRecord::Migration[8.1]
  def change
    create_table :event_scanner_invite_links do |t|
      t.references :organization, null: false, foreign_key: true
      t.references :event, null: false, foreign_key: true
      t.references :created_by_user, foreign_key: { to_table: :users }
      t.references :revoked_by_user, foreign_key: { to_table: :users }
      t.string :token_digest, limit: 64, null: false
      t.string :label, limit: 120
      t.integer :status, null: false, default: 0
      t.integer :max_uses
      t.integer :uses_count, null: false, default: 0
      t.datetime :expires_at, null: false
      t.datetime :revoked_at
      t.datetime :retention_anonymized_at
      t.timestamps

      t.index :token_digest, unique: true
      t.index [:event_id, :status]
      t.check_constraint "status = ANY (ARRAY[0, 1])", name: "event_scanner_invite_links_status_valid"
      t.check_constraint "max_uses IS NULL OR max_uses > 0", name: "event_scanner_invite_links_max_uses_positive"
      t.check_constraint "uses_count >= 0", name: "event_scanner_invite_links_uses_count_nonnegative"
      t.check_constraint "max_uses IS NULL OR uses_count <= max_uses", name: "event_scanner_invite_links_uses_within_cap"
      t.check_constraint "char_length(token_digest) = 64", name: "event_scanner_invite_links_token_digest_length"
    end

    create_table :event_scanner_invite_redemptions do |t|
      t.references :event_scanner_invite_link, null: false, foreign_key: true,
        index: { name: "index_scanner_invite_redemptions_on_link_id" }
      t.references :organization, null: false, foreign_key: true
      t.references :event, null: false, foreign_key: true
      t.references :user, null: false, foreign_key: true
      t.references :revoked_by_user, foreign_key: { to_table: :users }
      t.integer :status, null: false, default: 0
      t.datetime :expires_at, null: false
      t.datetime :joined_at, null: false
      t.datetime :revoked_at
      t.timestamps

      t.index [:event_scanner_invite_link_id, :user_id], unique: true,
        name: "idx_scanner_invite_redemptions_link_user"
      t.index [:event_id, :user_id, :status],
        name: "idx_scanner_invite_redemptions_event_user_status"
      t.index [:organization_id, :user_id, :status],
        name: "idx_scanner_invite_redemptions_org_user_status"
      t.index [:user_id, :status, :expires_at],
        name: "idx_scanner_invite_redemptions_user_active"
      t.check_constraint "status = ANY (ARRAY[0, 1])", name: "event_scanner_invite_redemptions_status_valid"
    end
  end
end

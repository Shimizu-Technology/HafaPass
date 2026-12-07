# frozen_string_literal: true

class CreatePartnerStatsLinks < ActiveRecord::Migration[7.2]
  def change
    create_table :partner_stats_links do |t|
      t.references :promoter, null: false, foreign_key: { to_table: :promoters }
      t.references :event, null: false, foreign_key: { to_table: :events }
      t.string :token_digest, null: false, limit: 64
      t.string :salt, null: false, limit: 64
      t.integer :key_version, null: false
      t.references :created_by_user, foreign_key: { to_table: :users }
      t.references :revoked_by_user, foreign_key: { to_table: :users }
      t.datetime :revoked_at
      t.datetime :expires_at, null: false
      t.timestamps
    end

    add_index :partner_stats_links, :token_digest, unique: true
    add_check_constraint :partner_stats_links, "key_version > 0", name: "partner_stats_links_key_version_positive"
    add_index :partner_stats_links, [:event_id, :promoter_id],
      unique: true,
      where: "revoked_at IS NULL",
      name: "index_partner_stats_links_unique_active"
  end
end

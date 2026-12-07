# frozen_string_literal: true

class CreateSponsorClaimLinksAndClaims < ActiveRecord::Migration[8.1]
  def up
    create_table :sponsor_claim_links do |t|
      t.references :sponsor_package, null: false, index: false, foreign_key: true
      t.string :token_digest, limit: 64, null: false
      t.string :token_salt, limit: 64, null: false
      t.integer :secret_version, null: false
      t.integer :generation, null: false
      t.datetime :expires_at, null: false
      t.datetime :revoked_at
      t.references :created_by_user, foreign_key: { to_table: :users }
      t.timestamps
      t.index :token_digest, unique: true
      t.index [:sponsor_package_id], unique: true, where: "revoked_at IS NULL", name: "index_sponsor_claim_links_active_per_package"
      t.check_constraint "secret_version > 0", name: "sponsor_claim_links_positive_secret_version"
      t.check_constraint "generation > 0", name: "sponsor_claim_links_positive_generation"
    end

    create_table :sponsor_claims do |t|
      t.references :sponsor_package, null: false, index: false, foreign_key: true
      t.references :sponsor_claim_link, null: false, index: false, foreign_key: true
      t.string :claim_key_digest, limit: 64, null: false
      t.string :request_digest, limit: 64, null: false
      t.integer :status, default: 0, null: false
      t.string :lease_owner_digest, limit: 64
      t.datetime :lease_expires_at
      t.integer :recipient_count, default: 0, null: false
      t.jsonb :blind_receipt
      t.timestamps
      t.index [:sponsor_package_id, :claim_key_digest], unique: true, name: "index_sponsor_claims_unique_package_key"
      t.check_constraint "status IN (0, 1, 2)", name: "sponsor_claims_valid_status"
      t.check_constraint "recipient_count >= 0", name: "sponsor_claims_nonneg_count"
      t.check_constraint "(lease_owner_digest IS NULL) = (lease_expires_at IS NULL)", name: "sponsor_claims_lease_consistency"
    end
  end

  def down
    drop_table :sponsor_claims, if_exists: true
    drop_table :sponsor_claim_links, if_exists: true
  end
end

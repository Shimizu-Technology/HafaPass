# frozen_string_literal: true

class AddSponsorClaimToOrders < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def up
    safety_assured do
      add_column :orders, :sponsor_claim_id, :bigint, if_not_exists: true
      add_column :orders, :sponsor_claim_recipient_ordinal, :integer, if_not_exists: true
    end

    add_index :orders, [:sponsor_claim_id, :event_id, :sponsor_claim_recipient_ordinal],
      unique: true, where: "sponsor_claim_id IS NOT NULL",
      name: "index_orders_on_sponsor_claim_event_ordinal",
      algorithm: :concurrently, if_not_exists: true

    add_index :orders, :sponsor_claim_id,
      where: "sponsor_claim_id IS NOT NULL",
      name: "index_orders_on_sponsor_claim_id",
      algorithm: :concurrently, if_not_exists: true

    safety_assured do
      add_foreign_key :orders, :sponsor_claims, validate: false, if_not_exists: true
    end

    safety_assured do
      execute <<~SQL
        ALTER TABLE orders ADD CONSTRAINT orders_sponsor_claim_fields_together
          CHECK (
            (sponsor_claim_id IS NULL AND sponsor_claim_recipient_ordinal IS NULL) OR
            (sponsor_claim_id IS NOT NULL AND sponsor_claim_recipient_ordinal IS NOT NULL AND sponsor_claim_recipient_ordinal > 0)
          )
          NOT VALID
      SQL
    end
  end

  def down
    safety_assured do
      execute "ALTER TABLE orders DROP CONSTRAINT IF EXISTS orders_sponsor_claim_fields_together"
      remove_foreign_key :orders, :sponsor_claims, if_exists: true
    end
    remove_index :orders, name: "index_orders_on_sponsor_claim_id", if_exists: true
    remove_index :orders, name: "index_orders_on_sponsor_claim_event_ordinal", if_exists: true
    safety_assured do
      remove_column :orders, :sponsor_claim_recipient_ordinal, if_exists: true
      remove_column :orders, :sponsor_claim_id, if_exists: true
    end
  end
end

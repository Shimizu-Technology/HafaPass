# frozen_string_literal: true

class CreateSponsorPackages < ActiveRecord::Migration[8.1]
  def up
    lock_referenced_tables!("SHARE ROW EXCLUSIVE")

    create_table :sponsors do |t|
      t.references :organization, null: false, foreign_key: true
      t.string :name, limit: 160, null: false
      t.string :contact_name, limit: 160
      t.string :contact_email, limit: 255
      t.string :contact_phone, limit: 40
      t.string :tier, limit: 80
      t.string :agreement_reference, limit: 160
      t.datetime :archived_at
      t.datetime :retention_anonymized_at
      t.timestamps
      t.index "organization_id, lower(name)", name: "index_sponsors_on_org_and_lower_name"
    end

    create_table :sponsor_packages do |t|
      t.references :organization, null: false, index: false, foreign_key: true
      t.references :sponsor, null: false, foreign_key: true
      t.references :event, index: { where: "event_id IS NOT NULL" }, foreign_key: true
      t.references :event_series, index: { where: "event_series_id IS NOT NULL" }, foreign_key: true
      t.string :name, limit: 160, null: false
      t.integer :state, default: 0, null: false
      t.datetime :claim_deadline_at, null: false
      t.integer :per_claim_cap
      t.datetime :closed_at
      t.timestamps
      t.index [:organization_id, :state]
      t.check_constraint "state IN (0, 1, 2)", name: "sponsor_packages_valid_state"
      t.check_constraint "num_nonnulls(event_id, event_series_id) = 1", name: "sponsor_packages_one_selling_scope"
      t.check_constraint "per_claim_cap > 0", name: "sponsor_packages_positive_claim_cap"
    end

    create_table :sponsor_package_lines do |t|
      t.references :sponsor_package, null: false, index: false, foreign_key: true
      t.references :event, null: false, foreign_key: true
      t.references :ticket_type, null: false, index: false, foreign_key: true
      t.references :inventory_allocation, null: false, index: { unique: true }, foreign_key: true
      t.integer :per_type_cap
      t.timestamps
      t.index [:sponsor_package_id, :ticket_type_id], unique: true
      t.check_constraint "per_type_cap > 0", name: "sponsor_package_lines_positive_type_cap"
    end
  end

  def down
    lock_referenced_tables!("ACCESS EXCLUSIVE")

    drop_table :sponsor_package_lines
    drop_table :sponsor_packages
    drop_table :sponsors
  end

  private

  def lock_referenced_tables!(mode)
    # These are the locks PostgreSQL needs to add or drop the FKs. Fail before
    # the DDL if a lock is unavailable, so checkout can finish and we can retry.
    safety_assured do
      execute "LOCK TABLE organizations, events, event_series, ticket_types, inventory_allocations IN #{mode} MODE NOWAIT"
    end
  end
end

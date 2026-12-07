# frozen_string_literal: true

# p1.14 commission accounting (docs/design/hafapass-registration-2027-2026-12-03/design-p1.md §p1.14).
#
# Expand `promoter_commission_entries` with the dispute reversal and the finance
# reversal credit kinds, the dispute and adjustment FKs, and the finance
# authorizer and reason. The existing earn/payout/refund-reversal rows stay
# untouched, and the live refund reversal writer keeps writing kind 1 with the
# same `commission:refund:<id>` idempotency key. The new kind check is installed
# in a later migration so the existing kind check stays active until the whole
# expand-then-contract cycle is complete.
#
# Add two append-only journals: `promoter_commission_sale_effects` identifies a
# refund or dispute reversal exactly once across the webhook and the held
# release (one, and only one, of refund_id/dispute_id per row), and
# `promoter_commission_adjustments` records the finance authorization for a
# reversal credit with its scoped exception, its authorized budget, and the
# dispute when the approval resolves a late-win review.
#
# Add the nullable rate snapshot on `referral_attributions`. `OrderCreator#record_referral!`
# writes it from the locked promoter row for every new attribution. The existing
# column stays nullable so a legacy attribution still earns at the promoter's
# current rate on first fulfilment.
#
# Additive: columns, tables, FKs and unvalidated check constraints only. The
# concurrent indexes, the validation of the deferred checks and the guard
# replacement run in their own later migrations (`20261204041100`,
# `20261204041200`, `20261204041300`, `20261204041400`).
class ExpandCommissionEntriesAndAdjustmentJournals < ActiveRecord::Migration[8.1]
  def up
    add_column :referral_attributions, :commission_bps_snapshot, :integer
    add_check_constraint :referral_attributions,
      "commission_bps_snapshot IS NULL OR (commission_bps_snapshot >= 0 AND commission_bps_snapshot <= 10000)",
      name: "referral_attributions_commission_bps_snapshot_range",
      validate: false

    add_column :promoter_commission_entries, :dispute_id, :bigint
    add_column :promoter_commission_entries, :commission_adjustment_id, :bigint
    add_column :promoter_commission_entries, :authorized_by_user_id, :bigint
    add_column :promoter_commission_entries, :authorization_reason, :string, limit: 500

    create_table :promoter_commission_sale_effects do |t|
      t.bigint :order_id, null: false
      t.bigint :referral_attribution_id, null: false
      t.bigint :promoter_id, null: false
      t.bigint :refund_id
      t.bigint :dispute_id
      t.integer :reversed_cents, null: false
      t.datetime :applied_at, null: false
      t.timestamps
    end
    add_index :promoter_commission_sale_effects, :order_id,
      name: "index_promoter_commission_sale_effects_on_order_id"
    add_index :promoter_commission_sale_effects, :referral_attribution_id,
      name: "index_promoter_commission_sale_effects_on_attribution_id"
    add_index :promoter_commission_sale_effects, :promoter_id,
      name: "index_promoter_commission_sale_effects_on_promoter_id"
    add_index :promoter_commission_sale_effects, :refund_id, unique: true,
      where: "refund_id IS NOT NULL",
      name: "index_promoter_commission_sale_effects_on_refund_id"
    add_index :promoter_commission_sale_effects, :dispute_id, unique: true,
      where: "dispute_id IS NOT NULL",
      name: "index_promoter_commission_sale_effects_on_dispute_id"
    add_check_constraint :promoter_commission_sale_effects,
      "(refund_id IS NOT NULL)::int + (dispute_id IS NOT NULL)::int = 1",
      name: "promoter_commission_sale_effects_source_exclusive"
    add_check_constraint :promoter_commission_sale_effects,
      "reversed_cents >= 0",
      name: "promoter_commission_sale_effects_reversed_nonnegative"
    add_foreign_key :promoter_commission_sale_effects, :orders, on_delete: :restrict, validate: false
    add_foreign_key :promoter_commission_sale_effects, :referral_attributions, on_delete: :restrict, validate: false
    add_foreign_key :promoter_commission_sale_effects, :promoters, on_delete: :restrict, validate: false
    add_foreign_key :promoter_commission_sale_effects, :refunds, on_delete: :restrict, validate: false
    add_foreign_key :promoter_commission_sale_effects, :disputes, on_delete: :restrict, validate: false

    create_table :promoter_commission_adjustments do |t|
      t.bigint :order_id, null: false
      t.bigint :referral_attribution_id, null: false
      t.bigint :authorized_by_user_id, null: false
      t.bigint :reconciliation_exception_id, null: false
      t.bigint :dispute_id
      t.string :request_key, null: false, limit: 128
      t.string :request_digest, null: false, limit: 128
      t.string :approved_reason, null: false, limit: 500
      t.integer :authorized_credit_cents, null: false
      t.datetime :approved_at, null: false
      t.timestamps
    end
    add_index :promoter_commission_adjustments, :order_id,
      name: "index_promoter_commission_adjustments_on_order_id"
    add_index :promoter_commission_adjustments, :referral_attribution_id,
      name: "index_promoter_commission_adjustments_on_attribution_id"
    add_index :promoter_commission_adjustments, :authorized_by_user_id,
      name: "index_promoter_commission_adjustments_on_authorizer"
    add_index :promoter_commission_adjustments, :reconciliation_exception_id,
      name: "index_promoter_commission_adjustments_on_exception_id"
    add_index :promoter_commission_adjustments, :request_key, unique: true,
      name: "index_promoter_commission_adjustments_on_request_key"
    add_index :promoter_commission_adjustments, :dispute_id, unique: true,
      where: "dispute_id IS NOT NULL",
      name: "index_promoter_commission_adjustments_on_dispute_id"
    add_check_constraint :promoter_commission_adjustments,
      "authorized_credit_cents >= 0",
      name: "promoter_commission_adjustments_authorized_credit_nonnegative"
    add_foreign_key :promoter_commission_adjustments, :orders, on_delete: :restrict, validate: false
    add_foreign_key :promoter_commission_adjustments, :referral_attributions, on_delete: :restrict, validate: false
    add_foreign_key :promoter_commission_adjustments, :users, column: :authorized_by_user_id,
      on_delete: :restrict, validate: false
    add_foreign_key :promoter_commission_adjustments, :reconciliation_exceptions, on_delete: :restrict, validate: false
    add_foreign_key :promoter_commission_adjustments, :disputes, on_delete: :restrict, validate: false

    add_foreign_key :promoter_commission_entries, :disputes, on_delete: :restrict, validate: false
    add_foreign_key :promoter_commission_entries, :promoter_commission_adjustments,
      column: :commission_adjustment_id, on_delete: :restrict, validate: false
    add_foreign_key :promoter_commission_entries, :users, column: :authorized_by_user_id,
      on_delete: :restrict, validate: false
  end

  def down
    remove_foreign_key :promoter_commission_entries, column: :authorized_by_user_id,
      if_exists: true
    remove_foreign_key :promoter_commission_entries, column: :commission_adjustment_id,
      if_exists: true
    remove_foreign_key :promoter_commission_entries, :disputes, if_exists: true

    drop_table :promoter_commission_adjustments
    drop_table :promoter_commission_sale_effects

    remove_column :promoter_commission_entries, :authorization_reason, if_exists: true
    remove_column :promoter_commission_entries, :authorized_by_user_id, if_exists: true
    remove_column :promoter_commission_entries, :commission_adjustment_id, if_exists: true
    remove_column :promoter_commission_entries, :dispute_id, if_exists: true

    remove_check_constraint :referral_attributions,
      name: "referral_attributions_commission_bps_snapshot_range", if_exists: true
    remove_column :referral_attributions, :commission_bps_snapshot, if_exists: true
  end
end

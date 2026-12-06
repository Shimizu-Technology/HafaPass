# frozen_string_literal: true

require_relative "../../lib/organizer_fee_integrity"

# Organizer-paid fees for one event: the 50¢ cash box-office ticket fee and
# optional assisted event days. Additive only (three new tables, one new trigger
# pair on balance_adjustments), so the incumbent build keeps working: it never
# writes these tables, it reads organizer fee deductions as ordinary posted
# adjustments, and the database refuses its generic reversal of them and of a
# manual debit a fee collection cites.
#
# Every agreement starts as an inactive draft. Nothing is charged until an
# administrator records written organizer assent, the approved terms revision,
# the covered sales period and a separate activation approval.
class CreateOrganizerFeeAgreements < ActiveRecord::Migration[8.1]
  def up
    create_table :organizer_fee_agreements do |t|
      t.references :organization, null: false, foreign_key: { on_delete: :restrict }
      t.references :event, null: false, foreign_key: { on_delete: :restrict }, index: { unique: true }
      t.integer :status, null: false, default: 0
      t.integer :cash_ticket_fee_cents, null: false, default: 50
      t.integer :assisted_day_rate_cents, null: false, default: 45_000
      t.date :assisted_days, array: true, null: false, default: []
      t.integer :invoice_due_days, null: false, default: 15
      t.string :terms_revision
      t.datetime :covered_sales_starts_at
      t.datetime :covered_sales_ends_at
      t.datetime :organizer_assent_at
      t.text :organizer_assent_reference
      t.references :assent_recorded_by_user, foreign_key: { to_table: :users, on_delete: :restrict }
      t.datetime :activation_approved_at
      t.text :activation_approval_reference
      t.references :activation_approved_by_user, foreign_key: { to_table: :users, on_delete: :restrict }
      t.references :created_by_user, foreign_key: { to_table: :users, on_delete: :restrict }
      t.timestamps
      t.check_constraint "status IN (0, 1)", name: "organizer_fee_agreements_status_valid"
      t.check_constraint "cash_ticket_fee_cents BETWEEN 0 AND 10000", name: "organizer_fee_agreements_cash_fee_range"
      t.check_constraint "assisted_day_rate_cents BETWEEN 0 AND 1000000", name: "organizer_fee_agreements_day_rate_range"
      t.check_constraint "invoice_due_days BETWEEN 1 AND 90", name: "organizer_fee_agreements_due_days_range"
      t.check_constraint "covered_sales_starts_at IS NULL OR covered_sales_ends_at IS NULL OR " \
        "covered_sales_starts_at < covered_sales_ends_at", name: "organizer_fee_agreements_period_order"
      t.check_constraint "status = 0 OR (terms_revision IS NOT NULL AND covered_sales_starts_at IS NOT NULL AND " \
        "covered_sales_ends_at IS NOT NULL AND organizer_assent_at IS NOT NULL AND " \
        "organizer_assent_reference IS NOT NULL AND assent_recorded_by_user_id IS NOT NULL AND " \
        "activation_approved_at IS NOT NULL AND activation_approval_reference IS NOT NULL AND " \
        "activation_approved_by_user_id IS NOT NULL)", name: "organizer_fee_agreements_active_complete"
    end

    create_table :organizer_fee_entries do |t|
      t.references :organization, null: false, foreign_key: { on_delete: :restrict }
      t.references :event, null: false, foreign_key: { on_delete: :restrict }
      t.references :organizer_fee_agreement, null: false, foreign_key: { on_delete: :restrict }, index: false
      t.integer :sequence, null: false
      t.string :kind, null: false
      t.string :line
      t.string :source, null: false
      t.integer :amount_cents, null: false
      t.integer :due_delta_cents, null: false
      t.integer :invoice_delta_cents, null: false, default: 0
      t.integer :units
      t.integer :rate_cents
      t.date :assisted_days, array: true
      t.references :balance_adjustment, foreign_key: { on_delete: :restrict }, index: false
      t.string :invoice_reference
      t.date :invoice_due_on
      t.text :reference
      t.text :reason
      t.jsonb :metadata, null: false, default: {}
      t.string :idempotency_key, null: false
      t.references :created_by_user, foreign_key: { to_table: :users, on_delete: :restrict }
      t.datetime :created_at, null: false
      t.index [:organizer_fee_agreement_id, :sequence], unique: true, name: "index_organizer_fee_entries_on_agreement_sequence"
      t.index :idempotency_key, unique: true
      t.index :balance_adjustment_id, unique: true, where: "balance_adjustment_id IS NOT NULL"
      t.check_constraint "sequence > 0", name: "organizer_fee_entries_sequence_positive"
      t.check_constraint "amount_cents > 0", name: "organizer_fee_entries_amount_positive"
      t.check_constraint "kind IN ('charge', 'credit', 'deduction', 'deduction_reversal', 'collection', " \
        "'collection_refund', 'invoice', 'invoice_void')", name: "organizer_fee_entries_kind_valid"
      t.check_constraint "line IS NULL OR line IN ('cash_ticket_fee', 'assisted_day')", name: "organizer_fee_entries_line_valid"
      t.check_constraint "source IN ('assessment', 'manual', 'settlement')", name: "organizer_fee_entries_source_valid"
      t.check_constraint "(kind IN ('charge', 'credit')) = (line IS NOT NULL)", name: "organizer_fee_entries_line_for_charges"
      # Each kind moves the amount due and the open invoice balance one way.
      t.check_constraint <<~SQL.squish, name: "organizer_fee_entries_deltas_match_kind"
        CASE kind
          WHEN 'charge' THEN due_delta_cents = amount_cents AND invoice_delta_cents = 0
          WHEN 'credit' THEN due_delta_cents = -amount_cents AND invoice_delta_cents = 0
          WHEN 'deduction' THEN due_delta_cents = -amount_cents AND invoice_delta_cents = 0
          WHEN 'deduction_reversal' THEN due_delta_cents = amount_cents AND invoice_delta_cents = 0
          WHEN 'collection' THEN due_delta_cents = -amount_cents AND invoice_delta_cents BETWEEN -amount_cents AND 0
          WHEN 'collection_refund' THEN due_delta_cents = amount_cents AND invoice_delta_cents = 0
          WHEN 'invoice' THEN due_delta_cents = 0 AND invoice_delta_cents = amount_cents
          WHEN 'invoice_void' THEN due_delta_cents = 0 AND invoice_delta_cents = -amount_cents
          ELSE false
        END
      SQL
      t.check_constraint "(kind IN ('deduction', 'deduction_reversal')) = (balance_adjustment_id IS NOT NULL) OR " \
        "(kind = 'collection' AND balance_adjustment_id IS NOT NULL)", name: "organizer_fee_entries_adjustment_link"
      t.check_constraint "kind <> 'invoice' OR (invoice_reference IS NOT NULL AND invoice_due_on IS NOT NULL)",
        name: "organizer_fee_entries_invoice_details"
    end

    # Finance's audited decision for a cash return recorded by amount only:
    # how many paid ticket units it returned. Append-only: one original per
    # refund, and a correction supersedes exactly one earlier decision.
    create_table :organizer_fee_unit_reconciliations do |t|
      t.references :organizer_fee_agreement, null: false, foreign_key: { on_delete: :restrict }, index: false
      t.references :refund, null: false, foreign_key: { on_delete: :restrict }, index: false
      t.references :supersedes, foreign_key: { to_table: :organizer_fee_unit_reconciliations, on_delete: :restrict },
        index: { unique: true, where: "supersedes_id IS NOT NULL", name: "index_organizer_fee_unit_reconciliations_on_supersedes" }
      t.integer :excluded_units, null: false
      t.text :reason, null: false
      t.references :created_by_user, foreign_key: { to_table: :users, on_delete: :restrict }
      t.datetime :created_at, null: false
      t.index :organizer_fee_agreement_id, name: "index_organizer_fee_unit_reconciliations_on_agreement"
      t.index :refund_id, unique: true, where: "supersedes_id IS NULL",
        name: "index_organizer_fee_unit_reconciliations_original_per_refund"
      t.index :refund_id, name: "index_organizer_fee_unit_reconciliations_on_refund_id"
      t.check_constraint "excluded_units >= 0", name: "organizer_fee_unit_reconciliations_units_nonnegative"
    end

    safety_assured { execute OrganizerFeeIntegrity::SQL }
  end

  def down
    safety_assured { execute OrganizerFeeIntegrity::DOWN_SQL }
    drop_table :organizer_fee_unit_reconciliations
    drop_table :organizer_fee_entries
    drop_table :organizer_fee_agreements
  end
end

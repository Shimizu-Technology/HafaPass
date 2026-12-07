# frozen_string_literal: true

# p1.14. Validate the deferred constraints from `20261204041000`: the rate
# snapshot range, the widened kind check (`promoter_commission_entries_kind_valid_v2`),
# and the new FKs on the ledger and new journals. The guard replacement and
# the drop of the superseded check run after this, so every validation holds
# before the guard behaviour changes.
class ValidateCommissionExpansion < ActiveRecord::Migration[8.1]
  def up
    validate_check_constraint :referral_attributions,
      name: "referral_attributions_commission_bps_snapshot_range"
    validate_check_constraint :promoter_commission_entries,
      name: "promoter_commission_entries_kind_valid_v2"
    validate_foreign_key :promoter_commission_entries, :disputes
    validate_foreign_key :promoter_commission_entries,
      column: :commission_adjustment_id
    validate_foreign_key :promoter_commission_entries,
      column: :authorized_by_user_id
    validate_foreign_key :promoter_commission_sale_effects, :orders
    validate_foreign_key :promoter_commission_sale_effects, :referral_attributions
    validate_foreign_key :promoter_commission_sale_effects, :promoters
    validate_foreign_key :promoter_commission_sale_effects, :refunds
    validate_foreign_key :promoter_commission_sale_effects, :disputes
    validate_foreign_key :promoter_commission_adjustments, :orders
    validate_foreign_key :promoter_commission_adjustments, :referral_attributions
    validate_foreign_key :promoter_commission_adjustments, column: :authorized_by_user_id
    validate_foreign_key :promoter_commission_adjustments, :reconciliation_exceptions
    validate_foreign_key :promoter_commission_adjustments, :disputes
  end

  def down
    # Validation adds no schema objects. 20261204041000 removes the checks and FKs.
  end
end

# frozen_string_literal: true

require_relative "../../lib/financial_integrity"

# p1.14. Install the v2 `promoter_commission_entries` sale-effect guard and the
# v2 kind check. The commission branch of `hafapass_sale_effect_guard` is
# factored into its own trigger function so this migration can replace it
# alongside the kind check without editing the shared refund/dispute guard.
#
# After this migration the trigger refuses, for every writer (old or new):
#
#   - a new refund-reversal (kind 1) whose refund does not belong to the same
#     order and whose payment is not NULL or owned by the sale, which keeps
#     every running caller's `commission:refund:<id>` refund reversal path
#     compatible (and so does a legacy no-payment refund);
#   - a new dispute reversal (kind 3) whose dispute does not belong to the
#     same order, has a NULL payment, is not owned by the sale, is not on a
#     fulfilled order, is not in lost state, is already late-win, or still
#     has an open `never_fulfilled_sale_effects_held` hold for this same
#     dispute (the held-release path resolves that hold in the same
#     transaction as the deduction; unrelated holds on the order do not
#     block the write);
#   - a duplicate dispute reversal: any other kind-3 row on the same dispute;
#   - a kind-4 credit without a NULL direct `refund_id`/`dispute_id`, without
#     an adjustment, an authorizer and an authorization reason, and whose
#     amount is not positive.
#
# A late-win credit references its dispute only through
# `promoter_commission_adjustments.dispute_id`. The old kind check (ARRAY[0, 1,
# 2]) stays until `20261204041400` so nothing can write an unguarded kind 3 or 4
# between this migration and the next.
class InstallCommissionEntryV2Guard < ActiveRecord::Migration[8.1]
  def up
    safety_assured do
      execute FinancialIntegrity::COMMISSION_V2_SQL
      execute "INSERT INTO financial_cutovers (key) VALUES ('p114_commission_v2_guard') ON CONFLICT (key) DO NOTHING"
    end
  end

  def down
    safety_assured do
      execute <<~SQL
        DROP TRIGGER IF EXISTS promoter_commission_entries_v2_guard ON promoter_commission_entries;
        DROP TRIGGER IF EXISTS promoter_commission_entries_append_only ON promoter_commission_entries;
        DROP TRIGGER IF EXISTS promoter_commission_sale_effects_append_only ON promoter_commission_sale_effects;
        DROP TRIGGER IF EXISTS promoter_commission_adjustments_append_only ON promoter_commission_adjustments;
        DROP TRIGGER IF EXISTS promoter_commission_entries_no_truncate ON promoter_commission_entries;
        DROP TRIGGER IF EXISTS promoter_commission_sale_effects_no_truncate ON promoter_commission_sale_effects;
        DROP TRIGGER IF EXISTS promoter_commission_adjustments_no_truncate ON promoter_commission_adjustments;
        DROP TRIGGER IF EXISTS promoter_commission_sale_effects_same_order ON promoter_commission_sale_effects;
        DROP TRIGGER IF EXISTS promoter_commission_adjustments_same_order ON promoter_commission_adjustments;
        DROP FUNCTION IF EXISTS hafapass_commission_entry_v2_guard();
        DROP FUNCTION IF EXISTS hafapass_commission_sale_effect_same_order_guard();
        DROP FUNCTION IF EXISTS hafapass_commission_adjustment_same_order_guard();
      SQL
      # Restore the v1 trigger (refund-only, shared `hafapass_sale_effect_guard`).
      execute <<~SQL
        DROP TRIGGER IF EXISTS promoter_commission_entries_sale_ownership ON promoter_commission_entries;
        CREATE TRIGGER promoter_commission_entries_sale_ownership BEFORE INSERT ON promoter_commission_entries
          FOR EACH ROW WHEN (NEW.refund_id IS NOT NULL) EXECUTE FUNCTION hafapass_sale_effect_guard();
      SQL
    end
    # The `financial_cutovers` row is append-only; a rollback leaves it in place
    # as a record that this migration was ever applied.
  end
end

# frozen_string_literal: true

# p1.14. Final step of the expand-then-contract cycle: replace the old
# `promoter_commission_entries_kind_valid` check (ARRAY[0, 1, 2]) with the v2
# check that accepts dispute reversals (3) and reversal credits (4). The v2
# guard installed in `20261204041300` already refuses an unauthorized kind-3 or
# kind-4 row, so the check widen is the closing contraction only.
class SwapCommissionEntryKindCheck < ActiveRecord::Migration[8.1]
  def up
    # The v2 trigger installed in `20261204041300` already validates every
    # kind-3 and kind-4 row before the check widens, so the drop-and-add is a
    # closing contraction only. `safety_assured` covers the brief table-lock.
    safety_assured do
      execute <<~SQL
        ALTER TABLE promoter_commission_entries
          DROP CONSTRAINT IF EXISTS promoter_commission_entries_kind_valid;
      SQL
      add_check_constraint :promoter_commission_entries,
        "kind = ANY (ARRAY[0, 1, 2, 3, 4])",
        name: "promoter_commission_entries_kind_valid",
        validate: true
    end
  end

  def down
    remove_check_constraint :promoter_commission_entries,
      name: "promoter_commission_entries_kind_valid", if_exists: true
    safety_assured do
      execute <<~SQL
        ALTER TABLE promoter_commission_entries
          ADD CONSTRAINT promoter_commission_entries_kind_valid
          CHECK (kind = ANY (ARRAY[0, 1, 2]));
      SQL
    end
  end
end

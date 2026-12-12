# frozen_string_literal: true

# p1.14. Final step of the expand-then-contract cycle: drop the superseded
# `promoter_commission_entries_kind_valid` (ARRAY[0, 1, 2]) check. The widened
# replacement `promoter_commission_entries_kind_valid_v2` was installed
# `NOT VALID` in `20261204041000` and validated in `20261204041200`, so no
# unguarded kind-3 or kind-4 row can be written during the cutover. Only the
# contraction remains here, in a brief `safety_assured` statement that takes
# the catalog lock only long enough to drop the superseded constraint.
#
# `down` recreates `ARRAY[0, 1, 2]` only when no kind-3 or kind-4 row exists;
# otherwise it raises `ActiveRecord::IrreversibleMigration` so a rollback can
# never truncate the widened check against live data.
class SwapCommissionEntryKindCheck < ActiveRecord::Migration[8.1]
  def up
    safety_assured do
      execute <<~SQL
        ALTER TABLE promoter_commission_entries
          DROP CONSTRAINT IF EXISTS promoter_commission_entries_kind_valid;
      SQL
    end
  end

  def down
    live_count = select_value(<<~SQL).to_i
      SELECT COUNT(*) FROM promoter_commission_entries WHERE kind IN (3, 4)
    SQL
    if live_count.positive?
      raise ActiveRecord::IrreversibleMigration,
        "Refusing to reinstate ARRAY[0, 1, 2] while #{live_count} kind-3/kind-4 rows exist."
    end
    safety_assured do
      execute <<~SQL
        ALTER TABLE promoter_commission_entries
          ADD CONSTRAINT promoter_commission_entries_kind_valid
          CHECK (kind = ANY (ARRAY[0, 1, 2])) NOT VALID;
      SQL
      # Validate the reinstated check right away so rollback leaves the
      # constraint in validated state; this re-raises closed if a concurrent
      # kind-3/kind-4 row slipped in between the row count above and here.
      execute <<~SQL
        ALTER TABLE promoter_commission_entries
          VALIDATE CONSTRAINT promoter_commission_entries_kind_valid;
      SQL
    end
  end
end

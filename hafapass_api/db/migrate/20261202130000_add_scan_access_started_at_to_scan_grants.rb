# frozen_string_literal: true

# Tracks when each grant row last started granting scan access so live sync
# never bridges an earlier role/status/revocation gap.
#
# Backfill note: pre-deploy rows are initialized from the best available
# timestamp (accepted_at || created_at, created_at, or joined_at || created_at).
# Pre-existing role flips before this deploy (e.g. manager -> finance -> manager)
# cannot be reconstructed in live-sync columns; manager journal recovery with
# audit replay remains authoritative for those historical intervals.
class AddScanAccessStartedAtToScanGrants < ActiveRecord::Migration[8.1]
  def change
    add_column :organization_memberships, :scan_access_started_at, :datetime
    add_column :event_staff_assignments, :scan_access_started_at, :datetime
    add_column :event_scanner_invite_redemptions, :scan_access_started_at, :datetime

    reversible do |dir|
      dir.up do
        # Low-volume staff/grant tables; additive nullable column backfill with
        # no table rewrite or NOT NULL constraint.
        safety_assured do
          execute <<~SQL.squish
            UPDATE organization_memberships
            SET scan_access_started_at = COALESCE(accepted_at, created_at)
            WHERE status = 1
              AND (expires_at IS NULL OR expires_at > CURRENT_TIMESTAMP)
              AND scan_access_started_at IS NULL
          SQL

          execute <<~SQL.squish
            UPDATE event_staff_assignments
            SET scan_access_started_at = created_at
            WHERE status = 0
              AND (expires_at IS NULL OR expires_at > CURRENT_TIMESTAMP)
              AND scan_access_started_at IS NULL
          SQL

          execute <<~SQL.squish
            UPDATE event_scanner_invite_redemptions
            SET scan_access_started_at = COALESCE(joined_at, created_at)
            WHERE status = 0
              AND joined_at <= CURRENT_TIMESTAMP
              AND expires_at > CURRENT_TIMESTAMP
              AND (revoked_at IS NULL OR revoked_at > CURRENT_TIMESTAMP)
              AND scan_access_started_at IS NULL
          SQL
        end
      end
    end
  end
end

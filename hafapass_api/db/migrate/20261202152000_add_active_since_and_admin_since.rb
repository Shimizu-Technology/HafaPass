# frozen_string_literal: true

# Separates membership active continuity (active_since) from direct org-role
# scan continuity (scan_access_started_at), and adds platform-admin continuity
# (users.admin_since) so live offline scan sync never bridges an admin or
# membership gap while preserving valid scans for continuously assigned staff
# promoted to manager.
#
# Rolling-deploy note: pre-deploy rows are initialized here from the best
# available timestamps without touching updated_at, and Admissions::ScanAccessBackfill
# (invoked via RuntimeRecoveryJob on boot and for 24h) backfills any effective
# rows created by old-release processes during rollout.
class AddActiveSinceAndAdminSince < ActiveRecord::Migration[8.1]
  def change
    add_column :organization_memberships, :active_since, :datetime
    add_column :users, :admin_since, :datetime

    reversible do |dir|
      dir.up do
        # Low-volume staff/user tables; additive nullable column backfill with
        # no table rewrite, no NOT NULL constraint, and no updated_at mutation.
        safety_assured do
          execute <<~SQL.squish
            UPDATE organization_memberships
            SET active_since = COALESCE(accepted_at, created_at)
            WHERE status = 1
              AND (expires_at IS NULL OR expires_at > CURRENT_TIMESTAMP)
              AND active_since IS NULL
          SQL

          # scan_access_started_at on organization_memberships tracks direct
          # org-role scan authority (owner = 0, manager = 1); assignment-based
          # continuity uses active_since + event_staff_assignments.scan_access_started_at.
          execute <<~SQL.squish
            UPDATE organization_memberships
            SET scan_access_started_at = NULL
            WHERE status = 1
              AND role NOT IN (0, 1)
              AND scan_access_started_at IS NOT NULL
          SQL

          execute <<~SQL.squish
            UPDATE users
            SET admin_since = COALESCE(updated_at, created_at)
            WHERE role = 2
              AND admin_since IS NULL
          SQL

          execute <<~SQL.squish
            UPDATE scanner_devices
            SET authorization_started_at = created_at
            WHERE status = 0
              AND authorization_expires_at > CURRENT_TIMESTAMP
              AND authorization_started_at IS NULL
          SQL
        end
      end
    end
  end
end

# frozen_string_literal: true

module Admissions
  # Idempotent post-deploy backfill for continuity timestamps used by live
  # offline scan sync. During a rolling deploy, old API instances can accept
  # invitations, create assignments, redeem volunteer links, or promote admins
  # after the pre-deploy migration backfill ran, leaving these columns NULL.
  #
  # Runs on scheduler boot and periodically via RuntimeRecoveryJob for 24 hours.
  # Updates only the continuity columns (never updated_at) so legacy snapshot-less
  # HistoricalScanAuthority checks are never disturbed.
  class ScanAccessBackfill
    POST_BOOT_WINDOW_SECONDS = 24.hours.to_i
    BOOT_MONOTONIC = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    class << self
      def within_post_boot_window?(monotonic_now: Process.clock_gettime(Process::CLOCK_MONOTONIC))
        (monotonic_now - BOOT_MONOTONIC) <= POST_BOOT_WINDOW_SECONDS
      end

      def call(now: Time.current)
        direct_scan_role_values = OrganizationMembership.roles.values_at(
          *OrganizationMembership.roles.keys.select { |role| OrganizationMembership.direct_scan_role?(role) }
        )
        assignment_scan_role_values = EventStaffAssignment.roles.values_at(
          *EventStaffAssignment.roles.keys.select { |role| EventStaffAssignment.grants_scan_role?(role) }
        )

        memberships_active_since = OrganizationMembership
          .where(status: OrganizationMembership.statuses[:active], active_since: nil)
          .where("expires_at IS NULL OR expires_at > ?", now)
          .update_all("active_since = COALESCE(accepted_at, created_at)")

        memberships_scan_access = OrganizationMembership
          .where(status: OrganizationMembership.statuses[:active], role: direct_scan_role_values, scan_access_started_at: nil)
          .where("expires_at IS NULL OR expires_at > ?", now)
          .update_all("scan_access_started_at = COALESCE(accepted_at, created_at)")

        assignments = EventStaffAssignment
          .where(status: EventStaffAssignment.statuses[:active], role: assignment_scan_role_values, scan_access_started_at: nil)
          .where("expires_at IS NULL OR expires_at > ?", now)
          .update_all("scan_access_started_at = created_at")

        redemptions = EventScannerInviteRedemption
          .where(status: EventScannerInviteRedemption.statuses[:active], scan_access_started_at: nil)
          .where("joined_at <= ? AND expires_at > ? AND (revoked_at IS NULL OR revoked_at > ?)", now, now, now)
          .update_all("scan_access_started_at = COALESCE(joined_at, created_at)")

        admins = User
          .where(role: User.roles[:admin], admin_since: nil)
          .update_all("admin_since = COALESCE(updated_at, created_at)")

        devices = ScannerDevice
          .where(status: ScannerDevice.statuses[:active], authorization_started_at: nil)
          .where("authorization_expires_at > ?", now)
          .update_all("authorization_started_at = created_at")

        {
          memberships_active_since: memberships_active_since,
          memberships_scan_access: memberships_scan_access,
          assignments: assignments,
          redemptions: redemptions,
          admins: admins,
          devices: devices
        }
      end
    end
  end
end

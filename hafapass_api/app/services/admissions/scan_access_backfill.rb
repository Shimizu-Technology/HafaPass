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
    DEFAULT_ROLLOUT_GRACE_SECONDS = 900
    ROLLOUT_GRACE_ENV = "HAFAPASS_SCAN_ACCESS_ROLLOUT_GRACE_SECONDS"
    BOOT_MONOTONIC = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    class << self
      def within_post_boot_window?(monotonic_now: Process.clock_gettime(Process::CLOCK_MONOTONIC))
        (monotonic_now - BOOT_MONOTONIC) <= POST_BOOT_WINDOW_SECONDS
      end

      def rollout_grace_seconds
        raw = ENV[ROLLOUT_GRACE_ENV]
        return DEFAULT_ROLLOUT_GRACE_SECONDS if raw.nil? || raw.strip.empty?

        parsed = Integer(raw.strip, 10, exception: false)
        parsed && parsed >= 0 ? parsed : DEFAULT_ROLLOUT_GRACE_SECONDS
      end

      def tracking_started_at
        SiteSetting.pick(:scan_access_tracking_started_at)
      end

      # Records the rollout continuity cutoff once, idempotently, as
      # first-boot time + deploy-overlap grace allowance, and never moves it
      # later. Safe to call on scheduler boot and before each backfill.
      def ensure_tracking_started_at!(now: Time.current)
        existing = tracking_started_at
        return existing if existing.present?

        cutoff = now + rollout_grace_seconds.seconds
        settings = SiteSetting.first || SiteSetting.instance
        SiteSetting.where(id: settings.id, scan_access_tracking_started_at: nil)
          .update_all(scan_access_tracking_started_at: cutoff)
        SiteSetting.where(id: settings.id).pick(:scan_access_tracking_started_at)
      end

      def call(now: Time.current)
        cutoff = ensure_tracking_started_at!(now: now)
        direct_scan_role_values = OrganizationMembership.roles.values_at(
          *OrganizationMembership.roles.keys.select { |role| OrganizationMembership.direct_scan_role?(role) }
        )
        assignment_scan_role_values = EventStaffAssignment.roles.values_at(
          *EventStaffAssignment.roles.keys.select { |role| EventStaffAssignment.grants_scan_role?(role) }
        )

        memberships_active_since = OrganizationMembership
          .where(status: OrganizationMembership.statuses[:active], active_since: nil)
          .where("expires_at IS NULL OR expires_at > ?", now)
          .update_all(sanitize_greatest("active_since", "COALESCE(accepted_at, created_at)", cutoff))

        memberships_scan_access = OrganizationMembership
          .where(status: OrganizationMembership.statuses[:active], role: direct_scan_role_values, scan_access_started_at: nil)
          .where("expires_at IS NULL OR expires_at > ?", now)
          .update_all(sanitize_greatest("scan_access_started_at", "COALESCE(accepted_at, created_at)", cutoff))

        assignments = EventStaffAssignment
          .where(status: EventStaffAssignment.statuses[:active], role: assignment_scan_role_values, scan_access_started_at: nil)
          .where("expires_at IS NULL OR expires_at > ?", now)
          .update_all(sanitize_greatest("scan_access_started_at", "created_at", cutoff))

        redemptions = EventScannerInviteRedemption
          .where(status: EventScannerInviteRedemption.statuses[:active], scan_access_started_at: nil)
          .where("joined_at <= ? AND expires_at > ? AND (revoked_at IS NULL OR revoked_at > ?)", now, now, now)
          .update_all(sanitize_greatest("scan_access_started_at", "COALESCE(joined_at, created_at)", cutoff))

        admins = User
          .where(role: User.roles[:admin], admin_since: nil)
          .update_all(sanitize_greatest("admin_since", "COALESCE(updated_at, created_at)", cutoff))

        devices = ScannerDevice
          .where(status: ScannerDevice.statuses[:active], authorization_started_at: nil)
          .where("authorization_expires_at > ?", now)
          .update_all(sanitize_greatest("authorization_started_at", "created_at", cutoff))

        {
          memberships_active_since: memberships_active_since,
          memberships_scan_access: memberships_scan_access,
          assignments: assignments,
          redemptions: redemptions,
          admins: admins,
          devices: devices
        }
      end

      private

      def sanitize_greatest(column, expression, cutoff)
        ActiveRecord::Base.sanitize_sql_array(["#{column} = GREATEST(#{expression}, ?)", cutoff])
      end
    end
  end
end

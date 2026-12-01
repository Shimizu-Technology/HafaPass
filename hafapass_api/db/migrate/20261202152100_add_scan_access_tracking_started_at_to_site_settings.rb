# frozen_string_literal: true

# Records the one-time rollout cutoff (`scan_access_tracking_started_at`) on
# the singleton SiteSetting row. Set once idempotently by the new release on
# first scheduler boot or first Admissions::ScanAccessBackfill run (never moved
# later). Live offline sync clamps any fallback or pre-cutoff continuity
# timestamp to at least this cutoff so old-release gaps during a rolling deploy
# can never pass live sync; scans before the cutoff go through manager journal
# recovery (audit replay).
class AddScanAccessTrackingStartedAtToSiteSettings < ActiveRecord::Migration[8.1]
  def change
    add_column :site_settings, :scan_access_tracking_started_at, :datetime
  end
end

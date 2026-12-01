# frozen_string_literal: true

# Simulates a deployed environment where SolidQueue.on_scheduler_start has
# already recorded site_settings.scan_access_tracking_started_at in the past.
# Examples exercising uninitialized fail-closed behavior or rollout cutoff
# initialization pass `uninitialized_scan_access_tracking: true` (or clear
# site_settings.scan_access_tracking_started_at directly).
module ScanAccessTrackingTestHelper
  POST_ROLLOUT_TEST_CUTOFF = Time.utc(2020, 1, 1)

  def self.initialize_cutoff!
    return unless SiteSetting.table_exists?

    settings = SiteSetting.first || SiteSetting.instance
    if settings.scan_access_tracking_started_at.nil?
      SiteSetting.where(id: settings.id, scan_access_tracking_started_at: nil)
        .update_all(scan_access_tracking_started_at: POST_ROLLOUT_TEST_CUTOFF)
    end
  end
end

RSpec.configure do |config|
  config.before do |example|
    next if example.metadata[:uninitialized_scan_access_tracking]

    ScanAccessTrackingTestHelper.initialize_cutoff!
  end
end

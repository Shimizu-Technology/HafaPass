# frozen_string_literal: true

# Opt in with :post_rollout_scan_access when exercising established offline
# grants. By default the scheduler has not initialized the cutoff in tests.
# Non-transactional specs can initialize explicitly after resetting their data.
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
  config.before(post_rollout_scan_access: true) do
    ScanAccessTrackingTestHelper.initialize_cutoff!
  end
end

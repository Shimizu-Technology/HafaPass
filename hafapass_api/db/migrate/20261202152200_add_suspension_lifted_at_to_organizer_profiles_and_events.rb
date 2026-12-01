# frozen_string_literal: true

# Records when a suspension, sales suspension, policy hold, or ineligible
# lifecycle state was last lifted on an organizer profile, organization, or
# event row. Set in the same write as the reinstatement update (no extra row
# locks). Admissions::LiveScanAuthority clamps volunteer link-redemption grant
# start times to at least these timestamps so offline scans queued during an
# ineligible window cannot bridge reinstatement.
class AddSuspensionLiftedAtToOrganizerProfilesAndEvents < ActiveRecord::Migration[8.1]
  def change
    add_column :organizer_profiles, :suspension_lifted_at, :datetime
    add_column :organizations, :suspension_lifted_at, :datetime
    add_column :events, :suspension_lifted_at, :datetime
  end
end

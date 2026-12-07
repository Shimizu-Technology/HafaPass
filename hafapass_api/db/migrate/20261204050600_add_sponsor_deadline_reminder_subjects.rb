# frozen_string_literal: true

class AddSponsorDeadlineReminderSubjects < ActiveRecord::Migration[8.1]
  LEGACY_SUBJECTS = "order_id IS NOT NULL OR ticket_id IS NOT NULL OR event_id IS NOT NULL OR " \
    "organization_membership_id IS NOT NULL OR platform_invitation_id IS NOT NULL OR privacy_request_id IS NOT NULL OR " \
    "audience_mailing_id IS NOT NULL OR platform_subscriber_id IS NOT NULL"

  def up
    add_column :sponsor_packages, :reminder_24h_sent_at, :datetime
    add_column :message_deliveries, :sponsor_package_id, :bigint
    add_foreign_key :message_deliveries, :sponsor_packages, on_delete: :restrict, validate: false
    # Reminders also carry a selling event, so the prior build's subject check
    # and model validation keep accepting them after a code rollback.
    add_check_constraint :message_deliveries, "#{LEGACY_SUBJECTS} OR sponsor_package_id IS NOT NULL",
      name: "message_deliveries_subject_present_sponsor_package", validate: false
  end

  def down
    remove_check_constraint :message_deliveries, name: "message_deliveries_subject_present_sponsor_package"
    remove_foreign_key :message_deliveries, :sponsor_packages
    safety_assured do
      remove_column :message_deliveries, :sponsor_package_id
      remove_column :sponsor_packages, :reminder_24h_sent_at
    end
  end
end

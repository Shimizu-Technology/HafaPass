# frozen_string_literal: true

class DropEmailBaseDeliverySubjectCheck < ActiveRecord::Migration[8.1]
  LEGACY_SUBJECTS = "order_id IS NOT NULL OR ticket_id IS NOT NULL OR event_id IS NOT NULL OR " \
    "organization_membership_id IS NOT NULL OR platform_invitation_id IS NOT NULL OR privacy_request_id IS NOT NULL OR " \
    "audience_mailing_id IS NOT NULL OR platform_subscriber_id IS NOT NULL"

  def up
    remove_check_constraint :message_deliveries, name: "message_deliveries_subject_present_email_base"
  end

  def down
    # Drain delivery writers first. Keep the guard and validation atomic so a
    # concurrent package-only row cannot invalidate the restored check.
    safety_assured { execute "LOCK TABLE message_deliveries IN ACCESS EXCLUSIVE MODE" }
    if select_value("SELECT 1 FROM message_deliveries WHERE NOT (#{LEGACY_SUBJECTS}) LIMIT 1")
      raise ActiveRecord::IrreversibleMigration,
        "Reconcile sponsor-package-only message deliveries before restoring the email-base subject check"
    end

    add_check_constraint :message_deliveries, LEGACY_SUBJECTS,
      name: "message_deliveries_subject_present_email_base", validate: false
    validate_check_constraint :message_deliveries, name: "message_deliveries_subject_present_email_base"
  end
end

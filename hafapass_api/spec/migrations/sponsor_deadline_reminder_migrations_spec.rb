# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261204050600_add_sponsor_deadline_reminder_subjects")
require Rails.root.join("db/migrate/20261204050700_index_sponsor_deadline_reminders")
require Rails.root.join("db/migrate/20261204050900_drop_email_base_delivery_subject_check")

RSpec.describe "Sponsor deadline reminder migrations" do
  it "adds the foreign key and widened check unvalidated, then validates and drops the old check separately" do
    subjects = Rails.root.join("db/migrate/20261204050600_add_sponsor_deadline_reminder_subjects.rb").read
    expect(subjects).to include("validate: false")
    expect(subjects).not_to include("validate_")
    indexes = Rails.root.join("db/migrate/20261204050700_index_sponsor_deadline_reminders.rb").read
    expect(indexes).to include("disable_ddl_transaction!", "algorithm: :concurrently")
    validate = Rails.root.join("db/migrate/20261204050800_validate_sponsor_deadline_reminder_constraints.rb").read
    expect(validate).to include("validate_foreign_key :message_deliveries, :sponsor_packages",
      'validate_check_constraint :message_deliveries, name: "message_deliveries_subject_present_sponsor_package"')
    expect(AddSponsorDeadlineReminderSubjects::LEGACY_SUBJECTS).to eq(DropEmailBaseDeliverySubjectCheck::LEGACY_SUBJECTS)

    connection = ActiveRecord::Base.connection
    expect(connection.foreign_keys(:message_deliveries).find { |key| key.to_table == "sponsor_packages" })
      .to have_attributes(on_delete: :restrict)
    due = connection.indexes(:sponsor_packages).find { |index| index.name == "index_sponsor_packages_on_reminder_due" }
    expect(due).to have_attributes(columns: ["claim_deadline_at"], where: "((state = 1) AND (reminder_24h_sent_at IS NULL))")
  end

  it "restores and validates the email-base check atomically when every delivery has a legacy subject" do
    migration = DropEmailBaseDeliverySubjectCheck.new
    expect(migration).to receive(:execute).with("LOCK TABLE message_deliveries IN ACCESS EXCLUSIVE MODE").ordered
    expect(migration).to receive(:select_value).with(a_string_including("WHERE NOT (order_id IS NOT NULL")).ordered.and_return(nil)
    expect(migration).to receive(:add_check_constraint).with(:message_deliveries,
      DropEmailBaseDeliverySubjectCheck::LEGACY_SUBJECTS,
      name: "message_deliveries_subject_present_email_base", validate: false).ordered
    expect(migration).to receive(:validate_check_constraint)
      .with(:message_deliveries, name: "message_deliveries_subject_present_email_base").ordered

    migration.down
  end

  it "refuses rollback before changing schema when a package-only delivery exists" do
    event = create(:event)
    sponsor = event.organization.sponsors.create!(name: "Demo Sponsor")
    package = event.organization.sponsor_packages.create!(name: "Demo", sponsor: sponsor, event: event,
      claim_deadline_at: 1.day.from_now)
    MessageDelivery.create!(channel: "email", template: "sponsor_deadline_reminder", recipient: "contact@example.test",
      provider: "simulated", sponsor_package: package)
    migration = DropEmailBaseDeliverySubjectCheck.new
    allow(migration).to receive(:execute)
    expect(migration).not_to receive(:add_check_constraint)

    expect { ActiveRecord::Migration.suppress_messages { migration.down } }
      .to raise_error(ActiveRecord::IrreversibleMigration, /sponsor-package-only/)
  end
end

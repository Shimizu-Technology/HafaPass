# frozen_string_literal: true

require "rails_helper"

RSpec.describe SendSponsorDeadlineRemindersJob do
  include ActiveJob::TestHelper
  include ActiveSupport::Testing::TimeHelpers

  let(:created_at) { Time.zone.parse("2027-03-01 00:00:00 UTC") }
  let(:deadline) { created_at + 3.days }
  let(:run_at) { deadline - 12.hours }
  let(:event) { create(:event, :published, starts_at: deadline + 2.days, timezone: "Pacific/Guam", title: "Copa Night") }
  let(:organization) { event.organization }
  let(:actor) { create(:user) }
  let(:sponsor) do
    organization.sponsors.create!(name: "Demo Sponsor", contact_name: "Fixture Contact",
      contact_email: " Contact@Example.test ")
  end

  around do |example|
    previous = ENV[Sponsors::DeadlineReminders::ENV_FLAG]
    example.run
  ensure
    previous.nil? ? ENV.delete(Sponsors::DeadlineReminders::ENV_FLAG) : ENV[Sponsors::DeadlineReminders::ENV_FLAG] = previous
  end

  before do
    create(:organization_membership, organization: organization, user: actor, role: :manager)
    allow(Sponsors::PackageManager).to receive(:linking_enabled?).and_return(true)
  end

  def enable!
    ENV[Sponsors::DeadlineReminders::ENV_FLAG] = "true"
  end

  def hold_for(selling_event)
    type = create(:ticket_type, :free, event: selling_event, quantity_available: 4)
    allocation = type.inventory_allocations.build
    InventoryAllocationManager.new(allocation).save!(name: "Sponsor block", purpose: "sponsor", quantity: 2)
    allocation
  end

  def open_package(holds:, created: created_at, closes: deadline, **scope)
    travel_to(created) do
      scope = { event: event } if scope.empty?
      package = organization.sponsor_packages.create!({ name: "Gold Package", sponsor: sponsor,
        claim_deadline_at: closes }.merge(scope))
      manager = Sponsors::PackageManager.new(package, actor: actor)
      holds.each { |hold| manager.link!(hold) }
      manager.open!
      package.reload
    end
  end

  def reminder_jobs
    enqueued_jobs.select { |job| job["job_class"] == "MessageDeliveryJob" }
  end

  def reminders
    MessageDelivery.where(template: Sponsors::DeadlineReminders::TEMPLATE).order(:id)
  end

  it "is scheduled hourly in config/recurring.yml across environments" do
    schedule = YAML.safe_load(Rails.root.join("config/recurring.yml").read, aliases: true)

    %w[production staging development test].each do |env_name|
      entry = schedule.fetch(env_name).fetch("sponsor_deadline_reminders")
      expect(entry).to eq("class" => "SendSponsorDeadlineRemindersJob", "schedule" => "every hour")
    end
  end

  it "stays off unless the switch is exactly true" do
    package = open_package(holds: [hold_for(event)])

    [nil, "", "false", "1", "TRUE", "yes"].each do |value|
      value.nil? ? ENV.delete(Sponsors::DeadlineReminders::ENV_FLAG) : ENV[Sponsors::DeadlineReminders::ENV_FLAG] = value
      result = described_class.perform_now(at: run_at)

      expect(result).to have_attributes(packages_checked: 0, enqueued: 0, skipped: 0, failed: 0)
    end
    expect(reminders).to be_empty
    expect(package.reload.reminder_24h_sent_at).to be_nil
    expect(reminder_jobs).to be_empty
  end

  it "journals one reminder with the stamp and audit, then enqueues it after commit" do
    enable!
    package = open_package(holds: [hold_for(event)])
    committed_at_enqueue = []
    allow(MessageDeliveryJob).to receive(:perform_later).and_wrap_original do |original, delivery_id|
      committed_at_enqueue << ApplicationRecord.connection.open_transactions
      original.call(delivery_id)
    end
    baseline_transactions = ApplicationRecord.connection.open_transactions

    result = described_class.perform_now(at: run_at)

    expect(result).to have_attributes(packages_checked: 1, enqueued: 1, skipped: 0, failed: 0)
    delivery = reminders.sole
    expect(delivery).to have_attributes(status: "queued", event_id: event.id, sponsor_package_id: package.id,
      recipient: "contact@example.test", order_id: nil, ticket_id: nil,
      idempotency_key: "sponsor-deadline-reminder/#{package.id}/#{deadline.utc.iso8601(6)}")
    expect(delivery.metadata).to eq("claim_deadline_at" => deadline.utc.iso8601(6), "reminder_window" => "24h")
    expect(package.reload.reminder_24h_sent_at).to eq(run_at)
    expect(committed_at_enqueue).to eq([baseline_transactions])
    expect(reminder_jobs.map { |job| job["arguments"] }).to eq([[delivery.id]])

    audit = AuditLog.find_by!(action: "sponsor_package.deadline_reminder_queued")
    expect(audit).to have_attributes(auditable: package, organization_id: organization.id, event_id: event.id,
      source: "system")
    expect(audit.metadata).to include("message_delivery_id" => delivery.id, "event_id" => event.id)
  end

  it "sends nothing more on repeated worker runs" do
    enable!
    package = open_package(holds: [hold_for(event)])

    3.times { |index| described_class.perform_now(at: run_at + index.hours) }

    expect(reminders.count).to eq(1)
    expect(reminder_jobs.size).to eq(1)
    expect(package.reload.reminder_24h_sent_at).to eq(run_at)
    expect(AuditLog.where(action: "sponsor_package.deadline_reminder_queued").count).to eq(1)
  end

  it "reuses the journaled delivery instead of sending twice when a stamp is lost" do
    enable!
    package = open_package(holds: [hold_for(event)])
    described_class.perform_now(at: run_at)
    package.update_columns(reminder_24h_sent_at: nil)
    clear_enqueued_jobs

    result = described_class.perform_now(at: run_at + 1.hour)

    expect(result).to have_attributes(packages_checked: 1, enqueued: 0, skipped: 1, failed: 0)
    expect(reminders.count).to eq(1)
    expect(reminder_jobs).to be_empty
    expect(AuditLog.where(action: "sponsor_package.deadline_reminder_queued").count).to eq(1)
    expect(package.reload.reminder_24h_sent_at).to eq(run_at + 1.hour)
  end

  it "counts a privacy-suppressed reminder as skipped and does not enqueue it" do
    enable!
    package = open_package(holds: [hold_for(event)])
    allow(PrivacyEmailSuppression).to receive(:for?).and_return(true)

    result = described_class.perform_now(at: run_at)

    expect(result).to have_attributes(packages_checked: 1, enqueued: 0, skipped: 1, failed: 0)
    expect(reminders.sole).to have_attributes(status: "suppressed", sponsor_package_id: package.id)
    expect(reminder_jobs).to be_empty
    expect(package.reload.reminder_24h_sent_at).to eq(run_at)
    expect(AuditLog.where(action: "sponsor_package.deadline_reminder_queued").count).to eq(1)
  end

  it "skips a package without a contact email until a contact is added" do
    enable!
    sponsor.update!(contact_email: nil)
    package = open_package(holds: [hold_for(event)])

    expect(described_class.perform_now(at: run_at)).to have_attributes(packages_checked: 0, enqueued: 0)
    expect(Sponsors::DeadlineReminders.journal!(package.id, at: run_at)).to eq([:missing_contact, nil])
    expect(reminders).to be_empty
    expect(package.reload.reminder_24h_sent_at).to be_nil

    sponsor.update!(contact_email: "late-contact@example.test")
    described_class.perform_now(at: run_at + 1.hour)

    expect(reminders.sole.recipient).to eq("late-contact@example.test")
  end

  it "skips an anonymized sponsor and a placeholder contact" do
    enable!
    package = open_package(holds: [hold_for(event)])
    sponsor.update_columns(contact_email: GuestListEntry::PLACEHOLDER_EMAIL)
    described_class.perform_now(at: run_at)
    sponsor.update_columns(contact_email: "contact@example.test", retention_anonymized_at: run_at)
    described_class.perform_now(at: run_at)

    expect(reminders).to be_empty
    expect(package.reload.reminder_24h_sent_at).to be_nil
  end

  it "skips a package created less than 24 hours before its deadline" do
    enable!
    package = open_package(holds: [hold_for(event)], created: deadline - 23.hours)

    expect(described_class.perform_now(at: deadline - 20.hours)).to have_attributes(packages_checked: 0, enqueued: 0)
    expect(Sponsors::DeadlineReminders.journal!(package.id, at: deadline - 20.hours)).to eq([:recently_created, nil])
    expect(reminders).to be_empty
  end

  it "waits until the deadline is within 24 hours and skips closed or expired packages" do
    enable!
    package = open_package(holds: [hold_for(event)])

    expect(described_class.perform_now(at: deadline - 25.hours).packages_checked).to eq(0)
    expect(Sponsors::DeadlineReminders.journal!(package.id, at: deadline - 25.hours)).to eq([:not_due, nil])
    expect(Sponsors::DeadlineReminders.journal!(package.id, at: deadline)).to eq([:deadline_passed, nil])
    Sponsors::PackageManager.new(package, actor: actor).close!
    expect(described_class.perform_now(at: run_at).packages_checked).to eq(0)
    expect(Sponsors::DeadlineReminders.journal!(package.id, at: run_at)).to eq([:not_open, nil])
    expect(reminders).to be_empty
  end

  it "uses the extended deadline before the first reminder" do
    enable!
    package = open_package(holds: [hold_for(event)])
    later = deadline + 2.days
    travel_to(run_at - 1.hour) { Sponsors::PackageManager.new(package, actor: actor).extend!(later) }

    expect(described_class.perform_now(at: run_at).packages_checked).to eq(0)
    described_class.perform_now(at: later - 6.hours)

    expect(reminders.sole.metadata["claim_deadline_at"]).to eq(later.utc.iso8601(6))
  end

  it "sends one reminder per deadline after an extension and cancels the stale queued one" do
    enable!
    package = open_package(holds: [hold_for(event)])
    described_class.perform_now(at: run_at)
    first = reminders.sole
    later = deadline + 2.days

    travel_to(run_at + 1.hour) { Sponsors::PackageManager.new(package, actor: actor).extend!(later) }
    expect(package.reload.reminder_24h_sent_at).to be_nil

    travel_to(run_at + 2.hours) { MessageDeliveryJob.new.perform(first.id) }
    expect(first.reload).to have_attributes(status: "cancelled", last_error: "Sponsor package deadline changed")

    described_class.perform_now(at: later - 30.hours)
    expect(reminders.count).to eq(1)
    2.times { described_class.perform_now(at: later - 12.hours) }

    second = reminders.last
    expect(reminders.count).to eq(2)
    expect(second.idempotency_key).to eq("sponsor-deadline-reminder/#{package.id}/#{later.utc.iso8601(6)}")
    expect(second.metadata["claim_deadline_at"]).to eq(later.utc.iso8601(6))
  end

  it "sets a series reminder's event to the earliest linked selling event, breaking ties by ID" do
    enable!
    series = create(:event_series, organization: organization)
    later_night = create(:event, :published, organizer_profile: event.organizer_profile,
      starts_at: deadline + 5.days)
    tie_a = create(:event, :published, organizer_profile: event.organizer_profile, starts_at: deadline + 3.days)
    tie_b = create(:event, :published, organizer_profile: event.organizer_profile, starts_at: deadline + 3.days)
    unlinked_earliest = create(:event, :published, organizer_profile: event.organizer_profile,
      starts_at: deadline + 1.day)
    [later_night, tie_b, tie_a, unlinked_earliest].each_with_index do |night, position|
      series.event_series_memberships.create!(event: night, role: :regular_night, position: position)
    end
    package = open_package(holds: [hold_for(later_night), hold_for(tie_b), hold_for(tie_a)], event_series: series)

    described_class.perform_now(at: run_at)

    delivery = reminders.sole
    expect(delivery).to have_attributes(event_id: [tie_a.id, tie_b.id].min, sponsor_package_id: package.id)
    expect(package.event_id).to be_nil
  end

  it "puts undated linked series events after dated ones when choosing the reminder event" do
    enable!
    series = create(:event_series, organization: organization)
    undated = create(:event, :published, organizer_profile: event.organizer_profile, starts_at: deadline + 1.day)
    dated = create(:event, :published, organizer_profile: event.organizer_profile, starts_at: deadline + 6.days)
    [undated, dated].each_with_index do |night, position|
      series.event_series_memberships.create!(event: night, role: :regular_night, position: position)
    end
    package = open_package(holds: [hold_for(undated), hold_for(dated)], event_series: series)
    undated.update_columns(starts_at: nil, ends_at: nil, doors_open_at: nil)

    expect(described_class.perform_now(at: run_at)).to have_attributes(enqueued: 1, failed: 0)
    expect(reminders.sole).to have_attributes(event_id: dated.id, sponsor_package_id: package.id)
  end

  it "rolls back the stamp and delivery together when journaling fails" do
    enable!
    package = open_package(holds: [hold_for(event)])
    allow(AuditLogger).to receive(:record!).and_call_original
    allow(AuditLogger).to receive(:record!).with(hash_including(action: "sponsor_package.deadline_reminder_queued"))
      .and_raise(ActiveRecord::StatementInvalid, "synthetic audit failure")

    result = described_class.perform_now(at: run_at)

    expect(result).to have_attributes(failed: 1, enqueued: 0)
    expect(reminders).to be_empty
    expect(package.reload.reminder_24h_sent_at).to be_nil
    expect(reminder_jobs).to be_empty
  end

  describe "delivery" do
    it "renders an organizer-run reminder with no claim link and sends it once" do
      enable!
      package = open_package(holds: [hold_for(event)])
      described_class.perform_now(at: run_at)
      delivery = reminders.sole

      travel_to(run_at) { MessageDeliveryJob.new.perform(delivery.id) }
      travel_to(run_at) { MessageDeliveryJob.new.perform(delivery.id) }

      delivery.reload
      payload = delivery.effective_outbound_payload
      expect(delivery.status).to eq("sent")
      expect(payload).to include("to" => "contact@example.test")
      expect(payload.fetch("subject")).to include("Gold Package", "March 4, 2027")
      expect(payload.fetch("from")).to include(organization.name)
      expect(payload.fetch("html")).to include("Fixture Contact", "Gold Package", "Copa Night")
      expect(payload.fetch("html")).not_to match(/claim|token|href=/i)
      expect(package.reload.reminder_24h_sent_at).to eq(run_at)
    end

    it "cancels a queued reminder when the switch is turned off, the package closes or the contact changes" do
      enable!
      package = open_package(holds: [hold_for(event)])
      described_class.perform_now(at: run_at)
      delivery = reminders.sole

      ENV.delete(Sponsors::DeadlineReminders::ENV_FLAG)
      travel_to(run_at) { MessageDeliveryJob.new.perform(delivery.id) }
      expect(delivery.reload).to have_attributes(status: "cancelled", last_error: "Sponsor deadline reminders are disabled")

      enable!
      reasons = {
        -> { sponsor.update!(contact_email: "new-contact@example.test") } => "Sponsor contact email changed",
        -> { Sponsors::PackageManager.new(package, actor: actor).close! } => "Sponsor package is no longer open"
      }
      reasons.each do |change, reason|
        row = MessageDelivery.create!(delivery.attributes.slice("event_id", "sponsor_package_id", "channel", "template",
          "recipient", "provider", "metadata").merge("idempotency_key" => "fixture/#{reason}"))
        travel_to(run_at) { change.call }
        travel_to(run_at) { MessageDeliveryJob.new.perform(row.id) }
        expect(row.reload).to have_attributes(status: "cancelled", last_error: reason)
      end
    end

    it "cancels at dispatch once the deadline passes" do
      enable!
      open_package(holds: [hold_for(event)])
      described_class.perform_now(at: run_at)
      delivery = reminders.sole

      travel_to(deadline + 1.minute) { MessageDeliveryJob.new.perform(delivery.id) }

      expect(delivery.reload).to have_attributes(status: "cancelled", last_error: "Sponsor package deadline has passed")
    end
  end

  describe "encrypted journaling and replay", :webmock do
    let(:http) { instance_double(Net::HTTP) }

    around do |example|
      original = ENV["HAFAPASS_ENCRYPTED_DELIVERY_WRITES"]
      ENV["HAFAPASS_ENCRYPTED_DELIVERY_WRITES"] = "true"
      example.run
    ensure
      original.nil? ? ENV.delete("HAFAPASS_ENCRYPTED_DELIVERY_WRITES") : ENV["HAFAPASS_ENCRYPTED_DELIVERY_WRITES"] = original
    end

    before do
      allow(EmailService).to receive(:configured?).and_return(true)
      allow(Resend).to receive(:api_key).and_return("re_synthetic_p118_key")
      allow(HTTParty::ConnectionAdapter).to receive(:call).and_return(http)
    end

    def provider_response(status, body)
      response = Net::HTTPResponse::CODE_TO_OBJ.fetch(status.to_s).new("1.1", status.to_s, "Fixture")
      response["content-type"] = "application/json"
      response.body = body
      response.instance_variable_set(:@read, true)
      response
    end

    it "replays an ambiguous encrypted reminder byte-identically without regenerating it" do
      enable!
      package = open_package(holds: [hold_for(event)])
      described_class.perform_now(at: run_at)
      delivery = reminders.sole
      requests = []
      allow(http).to receive(:request) do |request|
        requests << [request.body.dup, request["Idempotency-Key"]]
        raise IOError, "synthetic response lost after provider acceptance" if requests.one?

        provider_response(200, '{"id":"sponsor_reminder_msg"}')
      end

      travel_to(run_at) do
        expect { MessageDeliveryJob.new.perform(delivery.id) }.to raise_error(IOError)
      end
      raw = ActiveRecord::Base.connection.select_one(
        "SELECT outbound_payload::text AS payload, outbound_wire_body, encrypted_outbound_wire_body " \
        "FROM message_deliveries WHERE id = #{Integer(delivery.id)}"
      )
      expect(raw).to include("payload" => "{}", "outbound_wire_body" => nil)
      expect(raw["encrypted_outbound_wire_body"]).to be_present
      expect(raw["encrypted_outbound_wire_body"]).not_to include("contact@example.test", "Gold Package")
      expect(delivery.reload).to have_attributes(status: "failed", provider_outcome_unknown: true)

      package.update!(name: "Renamed Package")
      sponsor.update_columns(contact_name: "Changed Contact")
      allow(EmailService).to receive(:prepare_delivery_payload).and_raise("Must never regenerate a prepared request")
      travel_to(run_at + 5.minutes) { MessageDeliveryJob.new.perform(delivery.id) }

      expect(requests.size).to eq(2)
      expect(requests.last[0].b).to eq(requests.first[0].b)
      expect(requests.map(&:last).uniq).to eq([delivery.idempotency_key])
      expect(requests.last[0]).to include("Gold Package")
      expect(delivery.reload).to have_attributes(status: "sent", provider_id: "sponsor_reminder_msg")
    end
  end

  describe "subject contract" do
    let(:legacy_subjects) do
      "order_id IS NOT NULL OR ticket_id IS NOT NULL OR event_id IS NOT NULL OR organization_membership_id IS NOT NULL " \
        "OR platform_invitation_id IS NOT NULL OR privacy_request_id IS NOT NULL OR audience_mailing_id IS NOT NULL " \
        "OR platform_subscriber_id IS NOT NULL"
    end

    it "keeps every reminder valid for the prior build's model and database subject check" do
      enable!
      night = create(:event, :published, organizer_profile: event.organizer_profile, starts_at: deadline + 4.days)
      series = create(:event_series, organization: organization)
      series.event_series_memberships.create!(event: night, role: :regular_night, position: 0)
      open_package(holds: [hold_for(event)])
      open_package(holds: [hold_for(night)], event_series: series)

      described_class.perform_now(at: run_at)

      expect(reminders.count).to eq(2)
      reminders.each do |delivery|
        prior_model_subjects = [delivery.audience_mailing_id, delivery.platform_subscriber_id, delivery.order_id,
          delivery.ticket_id, delivery.event_id, delivery.organization_membership_id, delivery.platform_invitation_id,
          delivery.privacy_request_id]
        expect(prior_model_subjects.compact).not_to be_empty
        expect(ActiveRecord::Base.connection.select_value(
          "SELECT (#{legacy_subjects}) FROM message_deliveries WHERE id = #{Integer(delivery.id)}"
        )).to be(true)
      end
    end

    it "accepts a package-only subject in the model and database and rejects a row without any subject" do
      package = open_package(holds: [hold_for(event)])
      attributes = { channel: "email", template: Sponsors::DeadlineReminders::TEMPLATE,
        recipient: "contact@example.test", provider: "simulated" }

      expect(MessageDelivery.new(attributes.merge(sponsor_package: package))).to be_valid
      orphan = MessageDelivery.new(attributes)
      expect(orphan).not_to be_valid
      expect(orphan.errors[:base]).to include("Order, ticket, event, sponsor package, or invitation is required")

      constraint = ActiveRecord::Base.connection.check_constraints(:message_deliveries)
        .find { |check| check.name == "message_deliveries_subject_present_sponsor_package" }
      expect(constraint.expression).to include("sponsor_package_id IS NOT NULL")
      expect(ActiveRecord::Base.connection.check_constraints(:message_deliveries).map(&:name))
        .not_to include("message_deliveries_subject_present_email_base")
      package_only = MessageDelivery.create!(attributes.merge(sponsor_package: package, idempotency_key: "fixture/package-only"))
      expect(package_only).to be_persisted
      expect do
        ActiveRecord::Base.transaction(requires_new: true) { package_only.update_columns(sponsor_package_id: nil) }
      end.to raise_error(ActiveRecord::StatementInvalid, /message_deliveries_subject_present_sponsor_package/)
    end

    it "classifies the template as transactional and links reminders to their package" do
      enable!
      package = open_package(holds: [hold_for(event)])
      described_class.perform_now(at: run_at)

      expect(MessageDelivery::EMAIL_TEMPLATE_CLASSIFICATION.fetch("sponsor_deadline_reminder")).to eq(:transactional)
      expect(reminders.sole).to be_transactional
      expect(package.message_deliveries).to eq([reminders.sole])
    end
  end
end

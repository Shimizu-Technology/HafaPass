# frozen_string_literal: true

require "rails_helper"

RSpec.describe RuntimeRecoveryJob do
  include ActiveSupport::Testing::TimeHelpers

  around do |example|
    previous_profile = ENV["HAFAPASS_RUNTIME"]
    previous_adapter = ActiveJob::Base.queue_adapter
    ENV["HAFAPASS_RUNTIME"] = "embedded"
    ActiveJob::Base.queue_adapter = :solid_queue
    example.run
  ensure
    ENV["HAFAPASS_RUNTIME"] = previous_profile
    ActiveJob::Base.queue_adapter = previous_adapter
  end

  %w[cancelled queued].each do |status|
    it "preserves #{status} when the mailing changes between selection and locking" do
      mailing = AudienceMailing.create!(created_by: create(:user), audience: "platform",
        subject: "Events", body: "Fixture", status: "scheduled", scheduled_at: 1.minute.ago)
      allow_any_instance_of(AudienceMailing).to receive(:with_lock).and_wrap_original do |method, &block|
        AudienceMailing.where(id: method.receiver.id).update_all(status: status)
        method.call(&block)
      end
      described_class.perform_now
      expect(mailing.reload.status).to eq(status)
      expect(mailing.blocked_reason).to be_nil
      expect(SolidQueue::Job.where(class_name: "AudienceMailingJob")).to be_empty
    end
  end

  let(:order) { create(:order, :completed) }

  def stale_cancellation_run(items: 1)
    event = create(:event, :cancelled)
    run = event.create_event_cancellation_refund_run!(started_by: create(:user))
    items.times do
      run.items.create!(order: create(:order, :completed, event: event), amount_cents: 500, status: :pending)
        .update_columns(updated_at: 11.minutes.ago)
    end
    run
  end

  def cancellation_jobs(run)
    SolidQueue::Job.where(class_name: "EventCancellationRefundJob")
      .where("arguments::jsonb -> 'arguments' = ?::jsonb", [run.id].to_json)
  end

  it "limits cancellation recovery by run, so a large stuck run with a live job cannot starve a lost one" do
    stub_const("RuntimeRecoveryJob::BATCH_SIZE", 1)
    starving = stale_cancellation_run(items: 4)
    EventCancellationRefundJob.perform_later(starving.id)
    lost = stale_cancellation_run

    described_class.perform_now
    expect(cancellation_jobs(starving).count).to eq(1)
    expect(cancellation_jobs(lost).count).to eq(1)
  end

  it "re-enqueues a run still waiting on a dispute only once that dispute has closed" do
    # The dispute's own wake-up was lost; only the sweep can find the run.
    allow(EventCancellationRefundItem).to receive(:resume_runs_for_order!)
    closed_run = stale_cancellation_run
    closed_run.items.sole.update_columns(status: EventCancellationRefundItem.statuses[:waiting_on_dispute])
    order = closed_run.items.sole.order
    Dispute.create!(order: order, provider: "stripe", provider_dispute_id: "dp_closed", status: :won, amount_cents: 100,
      currency: "usd", opened_at: 2.days.ago, closed_at: 1.day.ago)
    open_run = stale_cancellation_run
    open_run.items.sole.update_columns(status: EventCancellationRefundItem.statuses[:waiting_on_dispute])
    Dispute.create!(order: open_run.items.sole.order, provider: "stripe", provider_dispute_id: "dp_open", status: :open,
      amount_cents: 100, currency: "usd", opened_at: 1.day.ago)

    described_class.perform_now
    expect(cancellation_jobs(closed_run).count).to eq(1)
    expect(cancellation_jobs(open_run)).to be_empty
  end

  it "does not let runs whose failure is still cooling down crowd a later stale run out of the batch" do
    stub_const("RuntimeRecoveryJob::BATCH_SIZE", 1)
    cooling = stale_cancellation_run
    EventCancellationRefundJob.perform_later(cooling.id)
    job = cancellation_jobs(cooling).sole
    job.ready_execution.destroy!
    SolidQueue::FailedExecution.create!(job: job, created_at: 1.minute.ago,
      error: { exception_class: "SolidQueue::Processes::ProcessPrunedError", message: "Worker died", backtrace: [] }.to_json)
    later = stale_cancellation_run

    described_class.perform_now
    expect(cancellation_jobs(later).count).to eq(1)
    expect(job.reload.failed_execution).to be_present
  end

  it "retries a cancellation run whose only job failed, once the failure is ten minutes old" do
    run = stale_cancellation_run
    EventCancellationRefundJob.perform_later(run.id)
    job = cancellation_jobs(run).sole
    job.ready_execution.destroy!
    SolidQueue::FailedExecution.create!(job: job, created_at: 1.minute.ago,
      error: { exception_class: "SolidQueue::Processes::ProcessPrunedError", message: "Worker died", backtrace: [] }.to_json)

    described_class.perform_now
    expect(job.reload.failed_execution).to be_present

    job.failed_execution.update!(created_at: 11.minutes.ago)
    described_class.perform_now
    expect(job.reload.failed_execution).to be_nil
    # Ready, or blocked behind the job's own per-run concurrency limit.
    expect(job.ready_execution || job.blocked_execution).to be_present
    expect(cancellation_jobs(run).count).to eq(1)
  end

  it "re-enqueues a cancellation run whose pending items were never picked up, once" do
    event = create(:event, :cancelled)
    run = event.create_event_cancellation_refund_run!(started_by: create(:user))
    stale = run.items.create!(order: create(:order, :completed, event: event), amount_cents: 500, status: :pending)
    stale.update_columns(updated_at: 11.minutes.ago)
    fresh_run = create(:event, :cancelled).then { |other| other.create_event_cancellation_refund_run!(started_by: create(:user)) }
    fresh_run.items.create!(order: create(:order, :completed, event: fresh_run.event), amount_cents: 500, status: :pending)

    waiting_run = create(:event, :cancelled).then { |other| other.create_event_cancellation_refund_run!(started_by: create(:user)) }
    resolved = waiting_run.items.create!(order: create(:order, :completed, event: waiting_run.event), amount_cents: 500,
      status: :waiting_on_pending_refund)
    resolved.update_columns(updated_at: 11.minutes.ago)

    2.times { described_class.perform_now }
    jobs = SolidQueue::Job.where(class_name: "EventCancellationRefundJob")
    expect(jobs.map { |job| job.arguments["arguments"] }).to contain_exactly([run.id], [waiting_run.id])
  end

  it "recovers a committed outbox row without a queue entry and avoids another entry while one is pending" do
    delivery = MessageDelivery.create!(order: order, event: order.event, template: "order_confirmation",
      recipient: order.buyer_email, provider: "simulated", idempotency_key: "outbox-crash")
    described_class.perform_now
    jobs = SolidQueue::Job.where(class_name: "MessageDeliveryJob")
    expect(jobs.count).to eq(1)
    expect(jobs.first.arguments["arguments"]).to eq([delivery.id])
    described_class.perform_now
    expect(jobs.count).to eq(1)
  end

  it "recovers a committed event notice whose after-commit enqueue was lost" do
    change = order.event.event_changes.create!(change_type: "cancelled", occurred_at: 1.minute.ago)
    # Insert the committed row without running its normal enqueue callback.
    id = EventNoticeDispatch.insert_all!([{ event_change_id: change.id, dispatch_at: 1.minute.ago }]).rows.sole.sole

    2.times { described_class.perform_now }
    jobs = SolidQueue::Job.where(class_name: "DispatchEventNoticeJob")
    expect(jobs.sole.arguments["arguments"]).to eq([id])
  end

  ["ActiveJob::UnknownJobClassError", "StandardError"].each do |error|
    it "backs off recovering #{error} dispatch failures and caps recoveries" do
      change = order.event.event_changes.create!(change_type: "cancelled", occurred_at: Time.current)
      change.dispatch_notice!
      dispatch = change.notice_dispatch
      job = SolidQueue::Job.find_by!(class_name: "DispatchEventNoticeJob")
      fail_job = lambda do |at|
        job.reload.ready_execution.destroy!
        SolidQueue::FailedExecution.create!(job: job, created_at: at, error: {
          exception_class: error, message: "Fixture failure"
        })
      end
      [5, 10, 15].each_with_index do |delay, prior_attempts|
        # The same outbox row keeps its cap across multiple exhausted runs.
        fail_job.call((delay.minutes - 1.minute).ago)
        described_class.perform_now
        expect(dispatch.reload.recovery_attempts).to eq(prior_attempts)
        expect(job.reload.failed_execution).to be_present

        job.failed_execution.update!(created_at: delay.minutes.ago)
        2.times { described_class.perform_now }
        expect(dispatch.reload.recovery_attempts).to eq(prior_attempts + 1)
        expect(job.reload.ready_execution).to be_present
        expect(job.failed_execution).to be_nil
      end

      fail_job.call(1.day.ago)
      described_class.perform_now
      expect(job.reload.failed_execution).to be_present
      expect(SolidQueue::Job.where(class_name: "DispatchEventNoticeJob").count).to eq(1)
    end
  end

  it "keeps the original unknown acceptance payload/key but does not replay after the provider fence expires" do
    delivery = MessageDelivery.create!(order: order, event: order.event, template: "order_confirmation",
      recipient: order.buyer_email, provider: "resend", idempotency_key: "immutable-key", attempts: 1,
      status: :failed, provider_outcome_unknown: true, provider_attempted_at: 24.hours.ago,
      outbound_payload: { "to" => order.buyer_email, "subject" => "Original", "html" => "Original" })
    expect { described_class.perform_now }.not_to change { SolidQueue::Job.where(class_name: "MessageDeliveryJob").count }
    expect(delivery.reload).to have_attributes(provider_outcome_unknown: true, idempotency_key: "immutable-key")
    expect(delivery.outbound_payload["subject"]).to eq("Original")
  end

  it "recovers overdue reminders whose delayed queue entry was lost" do
    reminder = create(:event_reminder, event: order.event, remind_at: 1.minute.ago)
    described_class.perform_now
    expect(SolidQueue::Job.find_by!(class_name: "EventReminderJob").arguments["arguments"])
      .to eq([reminder.id, reminder.remind_at.iso8601])
  end

  it "retries only safe jobs interrupted by a dead runner and preserves ordinary failures for review" do
    first = MessageDeliveryJob.perform_later(123)
    second = StripeProcessingFeeJob.perform_later(456)
    purge_options = { event_id: 17, cursor: [17, 42, 105] }
    purge = PurgeRosterImportsJob.perform_later(**purge_options)
    [first, second, purge].each do |job|
      row = SolidQueue::Job.find_by!(active_job_id: job.job_id)
      row.ready_execution.destroy!
      exception_class = job == second ? "StripeProcessingFees::EvidenceError" : "SolidQueue::Processes::ProcessPrunedError"
      SolidQueue::FailedExecution.create!(job: row, error: { exception_class: exception_class, message: "fixture" })
    end
    described_class.perform_now
    expect(SolidQueue::Job.find_by!(active_job_id: first.job_id).ready_execution).to be_present
    expect(SolidQueue::Job.find_by!(active_job_id: second.job_id).failed_execution).to be_present
    recovered_purge = SolidQueue::Job.find_by!(active_job_id: purge.job_id)
    expect(recovered_purge.failed_execution).to be_nil
    expect(recovered_purge.ready_execution || recovered_purge.blocked_execution).to be_present
    expect(ActiveJob::Arguments.deserialize(recovered_purge.arguments.fetch("arguments"))).to eq([purge_options])
  end

  it "leaves interrupted bulk roster deliveries paused while release is OFF and retries interrupted standard mail" do
    bulk = MessageDelivery.create!(order: order, event: order.event, template: "order_confirmation",
      recipient: order.buyer_email, provider: "simulated", idempotency_key: "interrupted-bulk",
      delivery_lane: "bulk_transactional")
    standard = MessageDelivery.create!(order: order, event: order.event, template: "order_confirmation",
      recipient: order.buyer_email, provider: "simulated", idempotency_key: "interrupted-standard")
    rows = [bulk, standard].map do |delivery|
      row = SolidQueue::Job.find_by!(active_job_id: MessageDeliveryJob.perform_later(delivery.id).job_id)
      row.ready_execution.destroy!
      SolidQueue::FailedExecution.create!(job: row, error: { exception_class: "SolidQueue::Processes::ProcessPrunedError", message: "fixture" })
      row
    end
    allow(RosterImports::Config).to receive(:mail_release_enabled?).and_return(false)

    described_class.perform_now

    expect(rows.first.reload.failed_execution).to be_present
    expect(rows.first.ready_execution).to be_nil
    expect(rows.last.reload.failed_execution).to be_nil
    expect(rows.last.ready_execution).to be_present

    allow(RosterImports::Config).to receive(:mail_release_enabled?).and_return(true)
    described_class.perform_now
    expect(rows.first.reload.failed_execution).to be_nil
  end

  it "recovers orphaned claimed messages with the original acceptance identity" do
    delivery = MessageDelivery.create!(order: order, event: order.event, template: "order_confirmation",
      recipient: order.buyer_email, provider: "resend", idempotency_key: "lost-acceptance", attempts: 1,
      provider_outcome_unknown: true, provider_attempted_at: 1.minute.ago,
      outbound_payload: { "to" => order.buyer_email, "subject" => "Original", "html" => "Original" })
    job = MessageDeliveryJob.perform_later(delivery.id)
    row = SolidQueue::Job.find_by!(active_job_id: job.job_id)
    row.ready_execution.destroy!
    claim = SolidQueue::ClaimedExecution.new(job: row, process_id: nil)
    claim.save!(validate: false)
    SolidQueue::Supervisor.new(SolidQueue::Configuration.new).send(:fail_orphaned_executions)
    described_class.perform_now
    expect(row.reload.ready_execution).to be_present
    expect(delivery.reload.idempotency_key).to eq("lost-acceptance")
    expect(delivery.provider_outcome_unknown?).to be(true)
  end

  it "does not let fifty expired replay fences starve a later eligible outbox record" do
    50.times do |index|
      MessageDelivery.create!(order: order, event: order.event, template: "order_confirmation",
        recipient: order.buyer_email, provider: "resend", idempotency_key: "expired-#{index}", attempts: 1,
        provider_outcome_unknown: true, provider_attempted_at: 24.hours.ago)
    end
    eligible = MessageDelivery.create!(order: order, event: order.event, template: "order_confirmation",
      recipient: order.buyer_email, provider: "simulated", idempotency_key: "eligible")
    described_class.perform_now
    expect(SolidQueue::Job.find_by!(class_name: "MessageDeliveryJob").arguments["arguments"]).to eq([eligible.id])
  end

  it "reconciles a matching receipt after fifty unmatched receipts without resending accepted mail" do
    50.times do |index|
      MessageProviderEvent.create!(provider: "resend", provider_event_id: "orphan-#{index}",
        provider_message_id: "missing-#{index}", event_type: "email.delivered", occurred_at: Time.current,
        received_at: Time.current, payload: {})
    end
    delivery = MessageDelivery.create!(order: order, event: order.event, template: "order_confirmation",
      recipient: order.buyer_email, provider: "resend", idempotency_key: "accepted", status: :sent, provider_id: "accepted-id")
    receipt = MessageProviderEvent.create!(provider: "resend", provider_event_id: "matching", provider_message_id: "accepted-id",
      event_type: "email.delivered", occurred_at: Time.current, received_at: Time.current, payload: {})
    described_class.perform_now
    expect(receipt.reload.processed_at).to be_present
    expect(delivery.reload).to be_delivered
    expect(SolidQueue::Job.where(class_name: "MessageDeliveryJob")).to be_empty
  end

  it "recovers the current reminder schedule despite an obsolete future job for the same record" do
    reminder = create(:event_reminder, event: order.event, remind_at: 7.days.from_now)
    EventReminderJob.set(wait_until: reminder.remind_at).perform_later(reminder.id, reminder.remind_at.utc.iso8601)
    reminder.update!(remind_at: 1.minute.ago)
    described_class.perform_now
    args = SolidQueue::Job.where(class_name: "EventReminderJob").map { |job| job.arguments["arguments"] }
    expect(args).to include([reminder.id, reminder.remind_at.utc.iso8601])
    expect(args.length).to eq(2)
    described_class.perform_now
    expect(SolidQueue::Job.where(class_name: "EventReminderJob").count).to eq(2)
  end

  it "recovers an earlier campaign after a legacy future job outlives the reschedule commit" do
    campaign = CommunicationCampaign.create!(event: order.event, created_by_user: order.event.organizer_profile.user,
      name: "Fixture campaign", subject: "Fixture", body: "Synthetic", segment: { type: "all_attendees" },
      status: :scheduled, scheduled_at: 7.days.from_now)
    CommunicationCampaignJob.set(wait_until: campaign.scheduled_at).perform_later(campaign.id)
    campaign.update!(scheduled_at: 1.minute.ago)
    described_class.perform_now
    expected = [campaign.id, campaign.scheduled_at.utc.iso8601]
    expect(SolidQueue::Job.where(class_name: "CommunicationCampaignJob").map { |job| job.arguments["arguments"] }).to include(expected)
    described_class.perform_now
    expect(SolidQueue::Job.where(class_name: "CommunicationCampaignJob").count).to eq(2)
  end
  it "recovers an authorized audience dispatcher without duplicating pending work" do
    stub_const("ENV", ENV.to_h.merge("HAFAPASS_RUNTIME" => "embedded", "HAFAPASS_POSTAL_ADDRESS" => "TEST FIXTURE ADDRESS"))
    mailing = AudienceMailing.create!(created_by: create(:user, role: :admin), audience: "platform",
      subject: "Events", body: "Fixture", status: "queueing", scheduled_at: 1.minute.ago)
    described_class.perform_now
    jobs = SolidQueue::Job.where(class_name: "AudienceMailingJob")
    expect(jobs.count).to eq(1)
    expect(jobs.first.arguments["arguments"]).to eq([mailing.id])
    described_class.perform_now
    expect(jobs.count).to eq(1)
  end

  it "runs idempotent post-deploy scan continuity backfill with a one-time boot+grace cutoff without touching updated_at or non-effective rows, and stops after the 24h window" do
    profile = create(:organizer_profile, :verified)
    org = profile.organization
    event = create(:event, :published, organizer_profile: profile)

    manager = create(:user)
    manager_membership = create(:organization_membership, organization: org, user: manager, role: :manager,
      status: :active, accepted_at: 2.hours.ago)
    revoked_membership = create(:organization_membership, organization: org, user: create(:user), role: :manager,
      status: :revoked, invited_email: "revoked-backfill@example.com")

    door_user = create(:user)
    create(:organization_membership, organization: org, user: door_user, role: :scanner, status: :active, accepted_at: 2.hours.ago)
    assignment = create(:event_staff_assignment, organization: org, event: event, user: door_user, role: :scanner)
    revoked_assignment = create(:event_staff_assignment, organization: org, event: event, user: manager, role: :scanner, status: :revoked)

    volunteer = create(:user)
    _link, raw_token = ScannerInvites::Manager.create!(event: event, actor: profile.user)
    redemption = ScannerInvites::Manager.join!(token: raw_token, user: volunteer).fetch(:redemption)

    admin = create(:user, :admin)
    device = create(:scanner_device, organization: org, event: event, user: manager)

    # Simulate old-release rows created before rollout cutoff with missing continuity columns
    OrganizationMembership.where(id: manager_membership.id).update_all(active_since: nil, scan_access_started_at: nil)
    EventStaffAssignment.where(id: assignment.id).update_all(scan_access_started_at: nil)
    EventScannerInviteRedemption.where(id: redemption.id).update_all(scan_access_started_at: nil)
    User.where(id: admin.id).update_all(admin_since: nil)
    ScannerDevice.where(id: device.id).update_all(authorization_started_at: nil)

    manager_updated_at = manager_membership.reload.updated_at
    assignment_updated_at = assignment.reload.updated_at
    redemption_updated_at = redemption.reload.updated_at
    admin_updated_at = admin.reload.updated_at
    device_updated_at = device.reload.updated_at

    first_run_at = Time.current.change(usec: 0) + 10.minutes
    expected_cutoff = first_run_at + Admissions::ScanAccessBackfill::DEFAULT_ROLLOUT_GRACE_SECONDS.seconds
    travel_to(first_run_at) do
      described_class.perform_now
    end

    cutoff = SiteSetting.pick(:scan_access_tracking_started_at)
    expect(cutoff).to be_within(1.second).of(expected_cutoff)

    # Keep row timestamps independent of the cutoff, which sync applies to queued scans.
    expect(manager_membership.reload.active_since).to eq(manager_membership.accepted_at)
    expect(manager_membership.scan_access_started_at).to eq(manager_membership.accepted_at)
    expect(manager_membership.updated_at).to eq(manager_updated_at)

    expect(assignment.reload.scan_access_started_at).to eq(assignment.created_at)
    expect(assignment.updated_at).to eq(assignment_updated_at)

    expect(redemption.reload.scan_access_started_at).to eq(redemption.joined_at)
    expect(redemption.updated_at).to eq(redemption_updated_at)

    expect(admin.reload.admin_since).to eq(admin_updated_at)
    expect(admin.updated_at).to eq(admin_updated_at)

    expect(device.reload.authorization_started_at).to eq(device.created_at)
    expect(device.updated_at).to eq(device_updated_at)

    # An old-code write during the rollout overlap keeps its original timestamp too.
    overlap_staff = create(:user, email: "overlap-backfill@example.com")
    travel_to(first_run_at + 5.minutes) do
      overlap_membership = create(:organization_membership, organization: org, user: overlap_staff, role: :manager,
        status: :active, accepted_at: first_run_at + 5.minutes)
      OrganizationMembership.where(id: overlap_membership.id).update_all(active_since: nil, scan_access_started_at: nil)

      expect(Admissions::ScanAccessBackfill.call).to include(memberships_active_since: 1, memberships_scan_access: 1)
      expect(overlap_membership.reload.active_since).to eq(overlap_membership.accepted_at)
      expect(overlap_membership.scan_access_started_at).to eq(overlap_membership.accepted_at)
      expect(SiteSetting.pick(:scan_access_tracking_started_at)).to eq(cutoff)
    end

    # Non-effective rows stay NULL
    expect(revoked_membership.reload.active_since).to be_nil
    expect(revoked_membership.scan_access_started_at).to be_nil
    expect(revoked_assignment.reload.scan_access_started_at).to be_nil

    # Subsequent runs are idempotent (0 updates) and NEVER move scan_access_tracking_started_at
    travel_to(first_run_at + 1.hour) do
      expect(Admissions::ScanAccessBackfill.call).to eq(
        memberships_active_since: 0,
        memberships_scan_access: 0,
        assignments: 0,
        redemptions: 0,
        admins: 0,
        devices: 0
      )
      expect(SiteSetting.pick(:scan_access_tracking_started_at)).to eq(cutoff)
      expect(Admissions::ScanAccessBackfill.ensure_tracking_started_at!).to eq(cutoff)
    end

    # Custom HAFAPASS_SCAN_ACCESS_ROLLOUT_GRACE_SECONDS is honored on fresh initialization
    SiteSetting.update_all(scan_access_tracking_started_at: nil)
    stub_const("ENV", ENV.to_h.merge("HAFAPASS_SCAN_ACCESS_ROLLOUT_GRACE_SECONDS" => "300"))
    custom_boot = first_run_at + 2.hours
    expect(Admissions::ScanAccessBackfill.ensure_tracking_started_at!(now: custom_boot)).to eq(custom_boot + 300.seconds)

    # Past the 24h post-boot window, RuntimeRecoveryJob skips the backfill
    expect(Admissions::ScanAccessBackfill.within_post_boot_window?(
      monotonic_now: Admissions::ScanAccessBackfill::BOOT_MONOTONIC + 25.hours.to_i
    )).to be(false)
    allow(Admissions::ScanAccessBackfill).to receive(:within_post_boot_window?).and_return(false)
    expect(Admissions::ScanAccessBackfill).not_to receive(:call)
    described_class.perform_now
  end
end

RSpec.describe RuntimeRecoveryJob do
  it "moves fifty blocked mailings aside so a later eligible mailing recovers" do
    stub_const("ENV", ENV.to_h.merge("HAFAPASS_RUNTIME" => "embedded", "HAFAPASS_POSTAL_ADDRESS" => "TEST ADDRESS"))
    previous = ActiveJob::Base.queue_adapter
    actor = create(:user)
    50.times { AudienceMailing.create!(created_by: actor, audience: "platform", subject: "Blocked", body: "Fixture", status: "scheduled", scheduled_at: 1.minute.ago) }
    eligible = AudienceMailing.create!(created_by: create(:user, role: :admin), audience: "platform", subject: "Eligible", body: "Fixture", status: "scheduled", scheduled_at: 1.minute.ago)
    previous = ActiveJob::Base.queue_adapter
    ActiveJob::Base.queue_adapter = :solid_queue
    2.times { described_class.perform_now }
    expect(AudienceMailing.where(status: "blocked").count).to eq(50)
    expect(SolidQueue::Job.where(class_name: "AudienceMailingJob").map { |job| job.arguments["arguments"] }).to include([eligible.id])
  ensure
    ActiveJob::Base.queue_adapter = previous
  end
end

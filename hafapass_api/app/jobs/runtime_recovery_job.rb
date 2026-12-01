# frozen_string_literal: true

class RuntimeRecoveryJob < ApplicationJob
  # These jobs are domain-idempotent or only retrieve provider evidence. Never
  # reinterpret an arbitrary failed charge/refund/payout as permission to POST.
  SAFE_INTERRUPTED_JOBS = %w[MessageDeliveryJob StripeProcessingFeeJob SweepPendingStripeFeesJob
    ExpireInventoryHoldsJob ExpireSeatHoldsJob EventReminderJob CommunicationCampaignJob AudienceMailingJob
    PurgeMarketplaceAnalyticsJob RuntimeRetentionJob RuntimeRecoveryJob].freeze
  INTERRUPTED_ERRORS = %w[SolidQueue::Processes::ProcessPrunedError SolidQueue::Processes::ThreadTerminatedError
    SolidQueue::Processes::ProcessMissingError].freeze
  BATCH_SIZE = 50
  MAX_NOTICE_RECOVERIES = 3
  NOTICE_RECOVERY_BACKOFF = 5.minutes
  # A cancellation run whose job never ran (a crash between the commit and
  # the enqueue, or a lost queue row) still has items waiting to start.
  CANCELLATION_ITEM_STALE_AFTER = 10.minutes

  class << self
    def recoverable_deliveries(scope = MessageDelivery.all, now: Time.current)
      scope.where(status: [:queued, :failed], provider_id: [nil, ""])
        .where("attempts < 5 AND (send_lease_expires_at IS NULL OR send_lease_expires_at <= ?)", now)
        .where("NOT ((provider_outcome_unknown OR (provider = 'resend' AND provider_attempted_at IS NULL AND attempts > 0)) " \
          "AND COALESCE(provider_attempted_at, created_at) <= ?)", now - MessageDelivery::PROVIDER_REPLAY_WINDOW)
        .where(no_pending_job_sql("MessageDeliveryJob", "jsonb_build_array(message_deliveries.id)"))
    end

    def enqueue_unless_pending(job_class, *arguments)
      pending = SolidQueue::Job.where(finished_at: nil, class_name: job_class.name)
        .where("arguments::jsonb -> 'arguments' = ?::jsonb", arguments.to_json).exists?
      job_class.perform_later(*arguments) unless pending
    end

    def no_pending_job_sql(class_name, arguments_sql)
      "NOT EXISTS (SELECT 1 FROM solid_queue_jobs WHERE class_name = '#{class_name}' AND finished_at IS NULL " \
        "AND arguments::jsonb -> 'arguments' = #{arguments_sql})"
    end
  end

  def perform
    return unless RuntimeConfiguration.solid_queue?

    Admissions::ScanAccessBackfill.call if Admissions::ScanAccessBackfill.within_post_boot_window?

    failures = SolidQueue::FailedExecution.joins(:job)
    interrupted = failures.where(solid_queue_jobs: { class_name: SAFE_INTERRUPTED_JOBS })
      .where("error::jsonb ->> 'exception_class' IN (?)", INTERRUPTED_ERRORS)
    interrupted.limit(BATCH_SIZE).each(&:retry)
    recover_event_notice_dispatches
    recover_cancellation_refund_runs

    self.class.recoverable_deliveries.order(:id).limit(BATCH_SIZE).each do |delivery|
      next if delivery.provider_replay_expired?

      enqueue_unless_pending(MessageDeliveryJob, delivery.id)
    end
    EventReminder.pending.where("remind_at <= ?", Time.current)
      .where(no_pending_job_sql("EventReminderJob", scheduled_arguments_sql("event_reminders", "remind_at")))
      .order(:id).limit(BATCH_SIZE).each do |reminder|
      enqueue_unless_pending(EventReminderJob, reminder.id, reminder.remind_at.utc.iso8601)
    end
    CommunicationCampaign.scheduled.where("scheduled_at <= ?", Time.current)
      .where(no_pending_job_sql("CommunicationCampaignJob", scheduled_arguments_sql("communication_campaigns", "scheduled_at")))
      .order(:id).limit(BATCH_SIZE).each do |campaign|
      enqueue_unless_pending(CommunicationCampaignJob, campaign.id, campaign.scheduled_at.utc.iso8601)
    end
    AudienceMailing.where(status: %w[scheduled queueing]).where("scheduled_at IS NULL OR scheduled_at <= ?", Time.current)
      .where(no_pending_job_sql("AudienceMailingJob", "jsonb_build_array(audience_mailings.id)"))
      .order(:id).limit(BATCH_SIZE).each do |mailing|
      mailing.with_lock do
        next unless %w[scheduled queueing].include?(mailing.status)

        if (reason = mailing.block_reason)
          mailing.update!(status: "blocked", blocked_reason: reason)
        else
          enqueue_unless_pending(AudienceMailingJob, mailing.id)
        end
      end
    end
    MessageProviderEvent.where(processed_at: nil)
      .joins("INNER JOIN message_deliveries ON message_deliveries.provider = message_provider_events.provider " \
        "AND message_deliveries.provider_id = message_provider_events.provider_message_id")
      .order("message_provider_events.id").limit(BATCH_SIZE).each do |receipt|
      delivery = MessageDelivery.find_by(provider: receipt.provider, provider_id: receipt.provider_message_id)
      MessageProviderEventProcessor.reconcile_for!(delivery) if delivery
    end
  end

  private

  # Re-enqueues runs with pending items untouched for ten minutes. The job is
  # idempotent per item (its own locks and refund keys) and runs one at a time
  # per run (limits_concurrency), so an extra enqueue only repeats a check.
  def recover_cancellation_refund_runs
    # Also an item still waiting on a refund that has since resolved.
    waiting = EventCancellationRefundItem.waiting_on_pending_refund
      .where.not(order_id: Refund.pending.select(:order_id))
    run_ids = EventCancellationRefundItem.pending.or(waiting).where(updated_at: ..CANCELLATION_ITEM_STALE_AFTER.ago)
      .order(:id).limit(BATCH_SIZE * 4)
      .pluck(:event_cancellation_refund_run_id, :pass_night_run_id).flatten.compact.uniq.first(BATCH_SIZE)
    run_ids.each { |run_id| self.class.enqueue_unless_pending(EventCancellationRefundJob, run_id) }
  end

  def recover_event_notice_dispatches
    now = Time.current
    jobs = SolidQueue::Job.where(class_name: "DispatchEventNoticeJob")
    matching_jobs = jobs.where("arguments::jsonb -> 'arguments' = jsonb_build_array(event_notice_dispatches.id)")
    failures = SolidQueue::FailedExecution.where(job_id: matching_jobs.select(:id))
    pending = matching_jobs.where(finished_at: nil).where.not(id: SolidQueue::FailedExecution.select(:job_id))
    cooldown = failures.where("created_at + (event_notice_dispatches.recovery_attempts + 1) * (? * interval '1 second') > ?::timestamp",
      NOTICE_RECOVERY_BACKOFF.to_i, now)

    recoverable = EventNoticeDispatch.where(dispatched_at: nil, dispatch_at: ..now, recovery_attempts: ...MAX_NOTICE_RECOVERIES)
      .where("NOT EXISTS (?) AND NOT EXISTS (?)", pending.select(:id), cooldown.select(:id))
    recoverable.order(:dispatch_at, :id).limit(BATCH_SIZE).each do |dispatch|
      dispatch.with_lock("FOR NO KEY UPDATE") do
        next unless recoverable.exists?(dispatch.id)

        dispatch_jobs = jobs.where("arguments::jsonb -> 'arguments' = ?::jsonb", [dispatch.id].to_json)
        failure = SolidQueue::FailedExecution.where(job_id: dispatch_jobs.select(:id)).order(created_at: :desc, id: :desc).first
        if failure
          # Solid Queue resets Active Job's counters when requeueing a failure.
          failure.retry
          dispatch.increment!(:recovery_attempts)
        else
          dispatch.enqueue_dispatch
        end
      end
    end
  end

  def enqueue_unless_pending(job_class, *arguments)
    self.class.enqueue_unless_pending(job_class, *arguments)
  end

  def no_pending_job_sql(class_name, arguments_sql)
    self.class.no_pending_job_sql(class_name, arguments_sql)
  end

  def scheduled_arguments_sql(table, timestamp)
    "jsonb_build_array(#{table}.id, to_char(#{table}.#{timestamp}, 'YYYY-MM-DD\"T\"HH24:MI:SS\"Z\"'))"
  end
end

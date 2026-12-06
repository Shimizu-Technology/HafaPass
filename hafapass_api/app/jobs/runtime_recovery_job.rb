# frozen_string_literal: true

class RuntimeRecoveryJob < ApplicationJob
  # These jobs are domain-idempotent or only retrieve provider evidence. Never
  # reinterpret an arbitrary failed charge/refund/payout as permission to POST.
  SAFE_INTERRUPTED_JOBS = %w[MessageDeliveryJob StripeProcessingFeeJob SweepPendingStripeFeesJob
    ExpireInventoryHoldsJob ExpireSeatHoldsJob EventReminderJob CommunicationCampaignJob AudienceMailingJob
    PurgeMarketplaceAnalyticsJob PurgeRosterImportsJob RosterCommitRunJob RuntimeRetentionJob RuntimeRecoveryJob
    PrivacyRequestConfirmationCleanupJob].freeze
  INTERRUPTED_ERRORS = %w[SolidQueue::Processes::ProcessPrunedError SolidQueue::Processes::ThreadTerminatedError
    SolidQueue::Processes::ProcessMissingError].freeze
  BATCH_SIZE = 50
  MAX_NOTICE_RECOVERIES = 3
  NOTICE_RECOVERY_BACKOFF = 5.minutes
  # A cancellation run whose job never ran (a crash between the commit and
  # the enqueue, or a lost queue row) still has items waiting to start.
  CANCELLATION_ITEM_STALE_AFTER = 10.minutes

  class << self
    def privacy_cleanup_cursor_id
      @privacy_cleanup_cursor_mutex ||= Mutex.new
      @privacy_cleanup_cursor_mutex.synchronize { @privacy_cleanup_cursor_id || 0 }
    end

    def privacy_cleanup_cursor_id=(value)
      @privacy_cleanup_cursor_mutex ||= Mutex.new
      @privacy_cleanup_cursor_mutex.synchronize { @privacy_cleanup_cursor_id = Integer(value) }
    end

    def recoverable_deliveries(scope = MessageDelivery.all, now: Time.current)
      scope.where(status: [:queued, :failed], provider_id: [nil, ""])
        .where(superseded_at: nil)
        .where.not(template: "guest_privacy_challenge")
        .not_content_replay_blocked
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

    def enqueue_privacy_confirmation_cleanup!(privacy_request_id, wait_until: nil,
      require_no_pending_deliveries: false, current_active_job_id: nil, current_provider_job_id: nil)
      new.enqueue_privacy_confirmation_cleanup!(
        privacy_request_id,
        wait_until: wait_until,
        require_no_pending_deliveries: require_no_pending_deliveries,
        current_active_job_id: current_active_job_id,
        current_provider_job_id: current_provider_job_id
      )
    end
  end

  def enqueue_privacy_confirmation_cleanup!(privacy_request_id, wait_until: nil,
    require_no_pending_deliveries: false, current_active_job_id: nil, current_provider_job_id: nil)
    return nil if DataRetention.dry_run?

    unless solid_queue_privacy_cleanup_adapter?
      eligible = PrivacyRequest.transaction do
        locked_request = PrivacyRequest.lock("FOR NO KEY UPDATE").find_by(id: privacy_request_id)
        locked_request.present? &&
          privacy_cleanup_eligible?(
            locked_request,
            now: Time.current,
            require_no_pending_deliveries: require_no_pending_deliveries
          )
      end
      return nil unless eligible

      return if_wait_enqueue_privacy_cleanup(privacy_request_id, wait_until: wait_until)
    end

    PrivacyRequest.transaction do
      acquire_privacy_cleanup_recovery_lock!(privacy_request_id)
      locked_request = PrivacyRequest.lock("FOR NO KEY UPDATE").find_by(id: privacy_request_id)
      now = Time.current
      next nil unless locked_request &&
        privacy_cleanup_eligible?(
          locked_request,
          now: now,
          require_no_pending_deliveries: require_no_pending_deliveries
        )

      request_jobs = SolidQueue::Job.where(class_name: PRIVACY_CLEANUP_JOB_CLASS, finished_at: nil)
        .where("arguments::jsonb -> 'arguments' = ?::jsonb", [locked_request.id].to_json)
      effective_jobs = exclude_current_claimed_job(
        request_jobs,
        current_active_job_id: current_active_job_id,
        current_provider_job_id: current_provider_job_id
      )
      next nil if effective_jobs.where.not(id: SolidQueue::FailedExecution.select(:job_id)).exists?
      next nil if SolidQueue::FailedExecution.where(job_id: effective_jobs.select(:id))
        .where.not(old_worker_cleanup_failure_sql).exists?

      old_worker_failure = SolidQueue::FailedExecution
        .where(job_id: effective_jobs.select(:id))
        .where(old_worker_cleanup_failure_sql)
        .order(created_at: :desc, id: :desc)
        .first
      if old_worker_failure
        unless pending_confirmation_deliveries_scope(now: now).where(privacy_request_id: locked_request.id).exists?
          old_worker_failure.retry
        end
        old_worker_failure.job
      elsif !effective_jobs.exists?
        enqueue_privacy_cleanup_in_transaction!(locked_request.id, wait_until: wait_until)
      end
    end
  rescue ActiveRecord::RecordNotFound
    nil
  end

  def perform
    return unless RuntimeConfiguration.solid_queue?

    Admissions::ScanAccessBackfill.call if Admissions::ScanAccessBackfill.within_post_boot_window?

    failures = SolidQueue::FailedExecution.joins(:job)
    interrupted = failures.where(solid_queue_jobs: { class_name: SAFE_INTERRUPTED_JOBS })
      .where("error::jsonb ->> 'exception_class' IN (?)", INTERRUPTED_ERRORS)
    # The release switch OFF halts bulk roster recovery, including executions a
    # dead worker interrupted; standard deliveries keep retrying.
    interrupted = interrupted.where.not(interrupted_bulk_roster_delivery_sql) unless RosterImports::Config.mail_release_enabled?
    interrupted = interrupted.where.not(interrupted_ticket_reminder_delivery_sql) unless TicketReminders::Eligibility.enabled?
    interrupted.limit(BATCH_SIZE).each(&:retry)
    recover_event_notice_dispatches
    recover_cancellation_refund_runs
    recover_roster_commit_runs
    recover_message_deliveries
    recover_privacy_confirmation_cleanups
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

  # Re-enqueues runs with pending items untouched for ten minutes, or items
  # still waiting on a refund that has since resolved. The limit applies to
  # runs, not items, so one large stuck run cannot starve the others. A run
  # whose job is ready or claimed is left alone. A run whose only job failed
  # (a worker died mid-run) has that execution retried after the same ten
  # minutes: the job is idempotent under its own locks and per-item refund
  # keys, and an unknown provider result stays on its original key.
  def recover_cancellation_refund_runs
    cutoff = CANCELLATION_ITEM_STALE_AFTER.ago
    waiting = EventCancellationRefundItem.waiting_on_pending_refund.where.not(order_id: Refund.pending.select(:order_id))
    # ...and an item still waiting on a dispute that has since closed.
    disputed = EventCancellationRefundItem.waiting_on_dispute.where.not(order_id: Dispute.open.select(:order_id))
    stale = EventCancellationRefundItem.pending.or(waiting).or(disputed).where(updated_at: ..cutoff)
    jobs = SolidQueue::Job.where(class_name: "EventCancellationRefundJob")
      .where("solid_queue_jobs.arguments::jsonb -> 'arguments' = jsonb_build_array(event_cancellation_refund_runs.id)")
    active = jobs.where(finished_at: nil).where.not(id: SolidQueue::FailedExecution.select(:job_id))
    # A failure still inside the ten-minute delay is skipped before the limit,
    # so runs waiting it out never crowd later stale runs out of the batch.
    cooling = SolidQueue::FailedExecution.where(job_id: jobs.select(:id)).where("solid_queue_failed_executions.created_at > ?", cutoff)
    run_ids = EventCancellationRefundRun
      .where(id: stale.select("COALESCE(event_cancellation_refund_items.event_cancellation_refund_run_id, " \
        "event_cancellation_refund_items.pass_night_run_id)"))
      .where("NOT EXISTS (?)", active.select(1))
      .where("NOT EXISTS (?)", cooling.select(1))
      .order(:id).limit(BATCH_SIZE).pluck(:id)
    run_ids.each do |run_id|
      run_jobs = SolidQueue::Job.where(class_name: "EventCancellationRefundJob")
        .where("arguments::jsonb -> 'arguments' = ?::jsonb", [run_id].to_json)
      failure = SolidQueue::FailedExecution.where(job_id: run_jobs.select(:id)).order(created_at: :desc, id: :desc).first
      failure ? failure.retry : EventCancellationRefundJob.perform_later(run_id)
    end
  end

  # Re-enqueues roster commit runs whose enqueue was lost or whose worker lease
  # expired after a crash. Each run is strictly fenced by lease_token/lease_epoch
  # and recovers from persisted per-row items and canonical participant tickets.
  def recover_roster_commit_runs
    now = Time.current
    RosterImports::RunControl.expire_stale_runs!(at: now, limit: BATCH_SIZE)

    jobs = SolidQueue::Job.where(class_name: "RosterCommitRunJob")
      .where("solid_queue_jobs.arguments::jsonb -> 'arguments' = jsonb_build_array(roster_commit_runs.id)")
    active = jobs.where(finished_at: nil).where.not(id: SolidQueue::FailedExecution.select(:job_id))

    run_ids = RosterCommitRun.recoverable(now)
      .where("NOT EXISTS (?)", active.select(1))
      .order(:id)
      .limit(BATCH_SIZE)
      .pluck(:id)

    run_ids.each do |run_id|
      run_jobs = SolidQueue::Job.where(class_name: "RosterCommitRunJob")
        .where("arguments::jsonb -> 'arguments' = ?::jsonb", [run_id].to_json)
      failure = SolidQueue::FailedExecution.where(job_id: run_jobs.select(:id)).order(created_at: :desc, id: :desc).first
      failure ? failure.retry : RosterCommitRunJob.perform_later(run_id)
    end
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

  PRIVACY_CLEANUP_JOB_CLASS = "PrivacyRequestConfirmationCleanupJob"
  PRIVACY_CLEANUP_RECOVERY_LOCK_NAMESPACE = 20_261_204
  PRIVACY_CLEANUP_MAX_SCAN_BATCHES = 10

  def recover_privacy_confirmation_cleanups
    return if DataRetention.dry_run?

    now = Time.current
    cleanup_jobs = SolidQueue::Job.where(class_name: PRIVACY_CLEANUP_JOB_CLASS)
    matching_jobs = cleanup_jobs
      .where("solid_queue_jobs.arguments::jsonb -> 'arguments' = jsonb_build_array(privacy_requests.id)")
    active_jobs = matching_jobs.where(finished_at: nil)
      .where.not(id: SolidQueue::FailedExecution.select(:job_id))
    non_old_worker_failures = matching_jobs.where(finished_at: nil)
      .where(id: SolidQueue::FailedExecution.where.not(old_worker_cleanup_failure_sql).select(:job_id))
    pending_confirmations = pending_confirmation_deliveries_scope(now: now)
      .where("message_deliveries.privacy_request_id = privacy_requests.id")

    candidates = PrivacyRequest.where(kind: "deletion")
      .where.not(executed_at: nil)
      .where(
        "(result ? 'pending_confirmation_redaction_delivery_ids') " \
        "OR (result ->> 'confirmation_cleanup_pending' = 'true') " \
        "OR (result ->> 'confirmation_handoff_pending' = 'true')"
      )
      .where("NOT EXISTS (?)", active_jobs.select(1))
      .where("NOT EXISTS (?)", non_old_worker_failures.select(1))
      .where("NOT EXISTS (?)", pending_confirmations.select(1))
      .where("NOT (? AND ?)", Arel.sql(direct_legal_hold_sql), Arel.sql(protected_partial_audit_sql))

    start_cursor = self.class.privacy_cleanup_cursor_id
    cursor = start_cursor
    wrapped = false
    processed = 0
    batches_scanned = 0
    max_batches = [PRIVACY_CLEANUP_MAX_SCAN_BATCHES, 1].max

    while processed < BATCH_SIZE && batches_scanned < max_batches
      page_scope = candidates.where("privacy_requests.id > ?", cursor)
      page_scope = page_scope.where("privacy_requests.id <= ?", start_cursor) if wrapped
      batch = page_scope.order(:id).limit(BATCH_SIZE).to_a

      if batch.empty?
        if cursor.positive? && !wrapped
          cursor = 0
          wrapped = true
          next
        end
        cursor = 0
        break
      end

      batches_scanned += 1
      batch.each do |privacy_request|
        cursor = privacy_request.id
        next unless privacy_cleanup_or_handoff_due?(privacy_request, now: now)

        if enqueue_privacy_confirmation_cleanup!(privacy_request.id, require_no_pending_deliveries: true)
          processed += 1
          break if processed >= BATCH_SIZE
        end
      end

      if processed < BATCH_SIZE && batch.size < BATCH_SIZE
        if start_cursor.positive? && !wrapped
          cursor = 0
          wrapped = true
        else
          cursor = 0
          break
        end
      end
    end

    self.class.privacy_cleanup_cursor_id = cursor
  end

  def acquire_privacy_cleanup_recovery_lock!(privacy_request_id)
    ApplicationRecord.connection.exec_query(
      "SELECT 1 FROM pg_advisory_xact_lock($1, $2)",
      "Privacy cleanup recovery lock",
      [
        ActiveRecord::Relation::QueryAttribute.new(
          "namespace", PRIVACY_CLEANUP_RECOVERY_LOCK_NAMESPACE, ActiveRecord::Type::Integer.new
        ),
        ActiveRecord::Relation::QueryAttribute.new(
          "privacy_request_id", Integer(privacy_request_id), ActiveRecord::Type::Integer.new
        )
      ]
    )
  end

  def pending_confirmation_deliveries_scope(now:)
    active_lease = MessageDelivery.where("message_deliveries.send_lease_expires_at > ?", now)

    eligible_base = MessageDelivery
      .where("message_deliveries.template <> ?", PrivacyRequest::GUEST_CHALLENGE_TEMPLATE)
      .where("message_deliveries.provider_id IS NULL OR message_deliveries.provider_id = ''")
      .where(content_replay_blocked_at: nil, content_replay_block_reason: nil)
      .where("message_deliveries.attempts < 5")
      .where(
        "NOT ((message_deliveries.provider_outcome_unknown OR " \
        "(message_deliveries.provider = 'resend' AND message_deliveries.provider_attempted_at IS NULL AND message_deliveries.attempts > 0)) " \
        "AND COALESCE(message_deliveries.provider_attempted_at, message_deliveries.created_at) <= ?)",
        now - MessageDelivery::PROVIDER_REPLAY_WINDOW
      )

    scope = active_lease.or(eligible_base.where(status: :queued))
    failed_deliveries = pending_failed_confirmation_deliveries_scope(eligible_base, now: now)
    failed_deliveries ? scope.or(failed_deliveries) : scope
  end

  def pending_failed_confirmation_deliveries_scope(base_scope, now:)
    failed_in_horizon = base_scope
      .where(status: :failed)
      .where(
        "COALESCE(message_deliveries.failed_at, message_deliveries.updated_at, message_deliveries.created_at) > ?",
        now - PrivacyRequestProcessor::CONFIRMATION_FAILED_RETRY_HORIZON
      )
      .where("message_deliveries.created_at > ?", now - PrivacyRequestProcessor::CONFIRMATION_FAILED_MAX_AGE)

    adapter = MessageDeliveryJob.queue_adapter
    if PrivacyRequestProcessor.solid_queue_message_delivery_adapter?
      live_jobs = PrivacyRequestProcessor.live_solid_queue_delivery_jobs
        .where("solid_queue_jobs.arguments::jsonb -> 'arguments' = jsonb_build_array(message_deliveries.id)")
      failed_in_horizon.where("EXISTS (?)", live_jobs.select(1))
    elsif adapter.is_a?(ActiveJob::QueueAdapters::TestAdapter)
      ids = PrivacyRequestProcessor.pending_test_adapter_delivery_ids
      ids.any? ? failed_in_horizon.where(id: ids) : nil
    elsif defined?(ActiveJob::QueueAdapters::InlineAdapter) && adapter.is_a?(ActiveJob::QueueAdapters::InlineAdapter)
      nil
    else
      failed_in_horizon
    end
  end

  def privacy_cleanup_or_handoff_due?(privacy_request, now:)
    return false unless privacy_request.kind == "deletion" && privacy_request.executed_at.present?
    return false unless privacy_request.result.is_a?(Hash)

    cleanup_pending = privacy_request.result.key?("pending_confirmation_redaction_delivery_ids") ||
      privacy_request.result["confirmation_cleanup_pending"] == true
    cleanup_pending || privacy_handoff_recoverable?(privacy_request.result, now: now)
  end

  def privacy_cleanup_eligible?(privacy_request, now:, require_no_pending_deliveries: true)
    return false unless privacy_cleanup_or_handoff_due?(privacy_request, now: now)

    if RetentionGuard.protected?(privacy_request)
      return false if protected_partial_audit_exists?(privacy_request)
    end
    return true unless require_no_pending_deliveries

    !pending_confirmation_deliveries_scope(now: now)
      .where(privacy_request_id: privacy_request.id).exists?
  end

  def protected_partial_audit_exists?(privacy_request)
    scope = AuditLog.where(action: "privacy_request.executed", auditable: privacy_request)
    if privacy_request.result["execution_audit_pending"] == true
      scope.where(
        "metadata ->> 'phase' = ? OR (COALESCE(metadata ->> 'phase', '') IN ('', ?) AND metadata ->> 'protected_by_legal_hold' = 'true')",
        PrivacyRequestProcessor::PROTECTED_EXECUTION_PHASE,
        PrivacyRequestProcessor::CONFIRMATION_CLEANUP_PHASE
      ).exists?
    else
      scope.where(
        "metadata ->> 'phase' IN (?)",
        [PrivacyRequestProcessor::PROTECTED_CLEANUP_PHASE, PrivacyRequestProcessor::CONFIRMATION_CLEANUP_PHASE]
      ).exists?
    end
  end

  def direct_legal_hold_sql
    <<~SQL.squish
      EXISTS (
        SELECT 1 FROM legal_holds
        WHERE legal_holds.released_at IS NULL AND (
          (legal_holds.scope_type = 'buyer_email' AND legal_holds.scope_value = lower(privacy_requests.requester_email))
          OR (privacy_requests.user_id IS NOT NULL AND legal_holds.scope_type = 'user' AND legal_holds.scope_value = privacy_requests.user_id::text)
          OR (privacy_requests.order_id IS NOT NULL AND legal_holds.scope_type = 'order' AND legal_holds.scope_value = privacy_requests.order_id::text)
          OR (
            privacy_requests.order_id IS NOT NULL AND EXISTS (
              SELECT 1 FROM orders
              INNER JOIN events ON events.id = orders.event_id
              WHERE orders.id = privacy_requests.order_id AND (
                (legal_holds.scope_type = 'event' AND legal_holds.scope_value = orders.event_id::text)
                OR (legal_holds.scope_type = 'organization' AND legal_holds.scope_value = events.organization_id::text)
              )
            )
          )
        )
      )
    SQL
  end

  def protected_partial_audit_sql
    <<~SQL.squish
      EXISTS (
        SELECT 1 FROM audit_logs
        WHERE audit_logs.action = 'privacy_request.executed'
          AND audit_logs.auditable_type = 'PrivacyRequest'
          AND audit_logs.auditable_id = privacy_requests.id
          AND (
            CASE
            WHEN privacy_requests.result ->> 'execution_audit_pending' = 'true' THEN
              audit_logs.metadata ->> 'phase' = '#{PrivacyRequestProcessor::PROTECTED_EXECUTION_PHASE}'
              OR (
                COALESCE(audit_logs.metadata ->> 'phase', '') IN ('', '#{PrivacyRequestProcessor::CONFIRMATION_CLEANUP_PHASE}')
                AND audit_logs.metadata ->> 'protected_by_legal_hold' = 'true'
              )
            ELSE
              audit_logs.metadata ->> 'phase' IN ('#{PrivacyRequestProcessor::PROTECTED_CLEANUP_PHASE}', '#{PrivacyRequestProcessor::CONFIRMATION_CLEANUP_PHASE}')
            END
          )
      )
    SQL
  end

  # Only exclude the exact currently claimed execution of this job/arguments so
  # a claimed cleanup job can schedule its own delayed successor without
  # suppressing itself or duplicating any other pending/claimed/scheduled job.
  def exclude_current_claimed_job(scope, current_active_job_id:, current_provider_job_id:)
    return scope if current_active_job_id.blank? && current_provider_job_id.blank?

    claimed_scope = scope.where(id: SolidQueue::ClaimedExecution.select(:job_id))
    claimed_scope = claimed_scope.where(id: current_provider_job_id) if current_provider_job_id.present?
    claimed_scope = claimed_scope.where(active_job_id: current_active_job_id) if current_active_job_id.present?
    scope.where.not(id: claimed_scope.select(:id))
  end

  def solid_queue_privacy_cleanup_adapter?
    RuntimeConfiguration.solid_queue? &&
      PrivacyRequestConfirmationCleanupJob.queue_adapter.is_a?(ActiveJob::QueueAdapters::SolidQueueAdapter)
  end

  def if_wait_enqueue_privacy_cleanup(privacy_request_id, wait_until:)
    if wait_until
      PrivacyRequestConfirmationCleanupJob.set(wait_until: wait_until).perform_later(privacy_request_id)
    else
      PrivacyRequestConfirmationCleanupJob.perform_later(privacy_request_id)
    end
  end

  def privacy_handoff_recoverable?(result, now:)
    return false unless result["confirmation_handoff_pending"] == true

    raw_expires_at = result["confirmation_handoff_lease_expires_at"]
    return true if raw_expires_at.blank?

    Time.iso8601(raw_expires_at.to_s) <= now
  rescue ArgumentError
    true
  end

  # Insert the SolidQueue::Job inside the locked recovery transaction so a
  # competing sweep or direct delayed enqueue waiting on the per-request lock
  # observes it immediately after commit instead of racing after-commit callbacks.
  def enqueue_privacy_cleanup_in_transaction!(privacy_request_id, wait_until: nil)
    job = PrivacyRequestConfirmationCleanupJob.new(privacy_request_id)
    if wait_until
      job.scheduled_at = wait_until
      job.run_callbacks(:enqueue) do
        job.queue_adapter.enqueue_at(job, wait_until.to_f)
      end
    else
      job.run_callbacks(:enqueue) do
        job.queue_adapter.enqueue(job)
      end
    end
    job.successfully_enqueued = true
    job
  end

  def old_worker_cleanup_failure_sql
    <<~SQL.squish
      solid_queue_failed_executions.error::jsonb ->> 'exception_class' = 'ActiveJob::UnknownJobClassError'
      AND solid_queue_failed_executions.error::jsonb ->> 'message' LIKE '%#{PRIVACY_CLEANUP_JOB_CLASS}%'
    SQL
  end

  def enqueue_unless_pending(job_class, *arguments)
    self.class.enqueue_unless_pending(job_class, *arguments)
  end

  MAX_DELIVERY_RECOVERY_SCAN_BATCHES = 20

  def recover_message_deliveries
    # Recover priority (standard lane) deliveries first so bulk roster backlogs
    # or expired bulk rows can never starve paid checkout receipts or refunds.
    standard_scope = self.class.recoverable_deliveries.where.not(delivery_lane: "bulk_transactional")
    standard_scope = standard_scope.where.not(template: TicketReminders::Eligibility::TEMPLATE) unless TicketReminders::Eligibility.enabled?
    unless RosterImports::Config.mail_release_enabled?
      roster_order_ids = Order.where(source: Order::ROSTER_SOURCES).select(:id)
      standard_scope = standard_scope.where.not(
        template: TicketReminders::Eligibility::TEMPLATE,
        order_id: roster_order_ids
      )
    end
    recover_delivery_lane(standard_scope, paced: false)
    return unless RosterImports::Config.mail_release_enabled?

    recover_delivery_lane(
      self.class.recoverable_deliveries.where(delivery_lane: "bulk_transactional"),
      paced: true
    )
  end

  def recover_delivery_lane(scope, paced:)
    enqueued = 0
    cursor = 0
    batches = 0

    while enqueued < BATCH_SIZE && batches < MAX_DELIVERY_RECOVERY_SCAN_BATCHES
      batch = scope.where("message_deliveries.id > ?", cursor).order(:id).limit(BATCH_SIZE).to_a
      break if batch.empty?

      batches += 1
      batch.each do |delivery|
        cursor = delivery.id
        next if delivery.content_replay_blocked? || delivery.provider_replay_expired? || delivery.superseded?

        if RosterImports::MailReleaser.delivery_ineligibility_reason(delivery).present?
          cancel_ineligible_roster_delivery!(delivery)
          next
        end

        if paced
          enqueue_paced_unless_pending(delivery)
        else
          enqueue_unless_pending(MessageDeliveryJob, delivery.id)
        end
        enqueued += 1
        break if enqueued >= BATCH_SIZE
      end
    end
  end

  def cancel_ineligible_roster_delivery!(delivery)
    WaitlistLocks.for_delivery(delivery) do
      next if MessageDeliveryJob.terminal?(delivery)
      next if delivery.active_send_lease?

      current_reason = RosterImports::MailReleaser.delivery_ineligibility_reason(delivery)
      next unless current_reason.present?

      delivery.update!(
        status: :cancelled,
        last_error: current_reason,
        send_lease_token: nil,
        send_lease_expires_at: nil
      )
    end
  end

  def interrupted_bulk_roster_delivery_sql
    roster_sources = Order::ROSTER_SOURCES.map { |src| ActiveRecord::Base.connection.quote(src) }.join(", ")
    <<~SQL.squish
      solid_queue_jobs.class_name = 'MessageDeliveryJob' AND EXISTS (
        SELECT 1 FROM message_deliveries
        LEFT JOIN orders ON orders.id = message_deliveries.order_id
        WHERE (
          message_deliveries.delivery_lane = 'bulk_transactional'
          OR (message_deliveries.template = '#{TicketReminders::Eligibility::TEMPLATE}' AND orders.source IN (#{roster_sources}))
        )
          AND message_deliveries.id::text = solid_queue_jobs.arguments::jsonb -> 'arguments' ->> 0
      )
    SQL
  end

  def interrupted_ticket_reminder_delivery_sql
    <<~SQL.squish
      solid_queue_jobs.class_name = 'MessageDeliveryJob' AND EXISTS (
        SELECT 1 FROM message_deliveries
        WHERE message_deliveries.template = '#{TicketReminders::Eligibility::TEMPLATE}'
          AND message_deliveries.id::text = solid_queue_jobs.arguments::jsonb -> 'arguments' ->> 0
      )
    SQL
  end

  def enqueue_paced_unless_pending(delivery)
    pending = SolidQueue::Job.where(finished_at: nil, class_name: "MessageDeliveryJob")
      .where("arguments::jsonb -> 'arguments' = ?::jsonb", [delivery.id].to_json).exists?
    return if pending

    RosterImports::MailPacer.enqueue!(delivery)
  end

  def no_pending_job_sql(class_name, arguments_sql)
    self.class.no_pending_job_sql(class_name, arguments_sql)
  end

  def scheduled_arguments_sql(table, timestamp)
    "jsonb_build_array(#{table}.id, to_char(#{table}.#{timestamp}, 'YYYY-MM-DD\"T\"HH24:MI:SS\"Z\"'))"
  end
end

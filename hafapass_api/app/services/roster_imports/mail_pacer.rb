# frozen_string_literal: true

module RosterImports
  # Coordinates paced scheduling and quota visibility for bulk transactional
  # roster confirmation deliveries so normal paid checkout receipts on :emails
  # retain priority latency.
  module MailPacer
    module_function

    def enqueue!(delivery, min_wait_until: nil)
      return nil unless delivery&.persisted?
      return nil unless delivery.queued? || delivery.retryable?

      spacing = EmailRateSlot.bulk_transactional_spacing_seconds
      slot_time = EmailRateSlot.reserve_slot_time!(
        name: EmailRateSlot::DEFAULT_SLOT,
        spacing: spacing,
        min_time: min_wait_until
      )
      record_paced_slot!(delivery, slot_time)
      now = Time.current
      if slot_time > now
        MessageDeliveryJob.set(wait_until: slot_time).perform_later(delivery.id)
      else
        MessageDeliveryJob.perform_later(delivery.id)
      end
      slot_time
    rescue StandardError => e
      record_enqueue_failure(delivery, e)
      raise
    end

    # Persists the single reserved dispatch slot on the delivery so
    # MessageDeliveryJob executes on its reserved slot without double-reserving.
    def record_paced_slot!(delivery, slot_time)
      return nil unless delivery&.persisted? && slot_time.present?

      iso = slot_time.utc.iso8601(6)
      MessageDelivery.where(id: delivery.id, content_replay_blocked_at: nil).update_all(
        [
          "metadata = COALESCE(metadata, '{}'::jsonb) || jsonb_build_object('paced_slot_at', ?::text), updated_at = ?",
          iso,
          Time.current
        ]
      )
      if delivery.content_replay_blocked_at.nil?
        delivery.metadata = (delivery.metadata.is_a?(Hash) ? delivery.metadata : {}).merge("paced_slot_at" => iso)
        # The SQL update above already persisted the slot; keep the instance
        # clean so a later with_lock (lock!) does not refuse unsaved changes.
        delivery.clear_attribute_changes([:metadata])
      end
      slot_time
    end

    # True when Solid Queue already holds an unfinished MessageDeliveryJob for
    # this delivery. Other adapters cannot be inspected, so report false and
    # let callers enqueue (duplicate jobs are fenced by the send lease).
    def job_pending?(delivery_id)
      return false unless ActiveJob::Base.queue_adapter.is_a?(ActiveJob::QueueAdapters::SolidQueueAdapter)

      SolidQueue::Job.where(finished_at: nil, class_name: "MessageDeliveryJob")
        .where("arguments::jsonb -> 'arguments' = ?::jsonb", [delivery_id].to_json).exists?
    end

    def record_enqueue_failure(delivery, error)
      return unless delivery&.persisted?

      delivery.update(status: :failed, failed_at: Time.current, last_error: "#{error.class}: #{error.message}".first(1000))
    rescue StandardError => tracking_error
      Rails.logger.error("[RosterMailPacer] Unable to record enqueue failure: #{tracking_error.class}")
    end

    # Reports safe quota headroom status and this organizer's own 24h email
    # volume without exposing other organizers' raw platform send totals.
    def quota_status(event: nil, now: Time.current)
      daily_quota = Config.mail_daily_quota_limit
      window_start = now - 24.hours
      platform_sent_last_24h = quota_counted_scope(MessageDelivery.where(channel: "email"), window_start).count
      org_sent_last_24h = if event&.organization_id.present?
        quota_counted_scope(
          MessageDelivery.where(channel: "email").joins(:event).where(events: { organization_id: event.organization_id }),
          window_start
        ).count
      else
        0
      end

      remaining_headroom = [daily_quota - platform_sent_last_24h, 0].max
      spacing_seconds = EmailRateSlot.bulk_transactional_spacing_seconds
      held_count = event ? RosterParticipantTicket.where(event_id: event.id, status: "active", confirmation_state: "held").count : 0
      max_batch_size = MailReleaser::DEFAULT_BATCH_LIMIT
      next_batch_size = [held_count, max_batch_size].min
      sufficient_for_single = remaining_headroom >= 1
      sufficient_for_next_batch = remaining_headroom >= next_batch_size
      sufficient_for_held = remaining_headroom >= held_count
      headroom_status = if remaining_headroom.zero?
        "exhausted"
      elsif !sufficient_for_next_batch
        "insufficient"
      elsif !sufficient_for_held
        "low"
      else
        "available"
      end

      {
        mail_release_enabled: Config.mail_release_enabled?,
        provider_configured: EmailService.configured?,
        min_spacing_seconds: spacing_seconds,
        max_requests_per_second: (1.0 / spacing_seconds).round(2),
        max_batch_size: max_batch_size,
        next_batch_size: next_batch_size,
        organization_sent_or_queued_last_24h: org_sent_last_24h,
        held_pending_release: held_count,
        headroom_status: headroom_status,
        sufficient_headroom_for_single: sufficient_for_single,
        sufficient_headroom_for_next_batch: sufficient_for_next_batch,
        sufficient_headroom_for_held: sufficient_for_held
      }
    end

    # Counts mail that has used or will use provider quota: anything the
    # provider accepted in the window regardless of its latest status (a later
    # non-address failure keeps the accepted send), settled statuses in the
    # window, and every queued delivery still waiting for its first acceptance
    # regardless of age. Failures before provider acceptance are excluded.
    def quota_counted_scope(scope, window_start)
      table = MessageDelivery.quoted_table_name
      window_sql = "COALESCE(#{table}.sent_at, #{table}.provider_attempted_at, #{table}.created_at) >= :window_start"
      accepted_sql = "NULLIF(BTRIM(#{table}.provider_id), '') IS NOT NULL"
      scope.where(
        <<~SQL.squish,
          ((#{accepted_sql}) AND #{window_sql})
          OR (#{table}.status IN (:settled) AND #{window_sql})
          OR (#{table}.status = :queued AND NOT (#{accepted_sql}) AND #{table}.superseded_at IS NULL
            AND #{table}.attempts < :max_attempts)
        SQL
        window_start: window_start,
        settled: MessageDelivery.statuses.values_at("sent", "delivered", "delayed", "bounced", "complained"),
        queued: MessageDelivery.statuses.fetch("queued"),
        max_attempts: MessageDeliveryJob::MAX_RETRY_ATTEMPTS
      )
    end
  end
end

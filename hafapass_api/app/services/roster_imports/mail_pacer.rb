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
      end
      slot_time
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
      counted_statuses = [:queued, :sent, :delivered, :delayed, :bounced, :complained]
      platform_sent_last_24h = MessageDelivery.where(channel: "email")
        .where("COALESCE(sent_at, provider_attempted_at, created_at) >= ?", window_start)
        .where(status: counted_statuses)
        .count
      org_sent_last_24h = if event&.organization_id.present?
        MessageDelivery.where(channel: "email")
          .joins(:event)
          .where(events: { organization_id: event.organization_id })
          .where("COALESCE(message_deliveries.sent_at, message_deliveries.provider_attempted_at, message_deliveries.created_at) >= ?", window_start)
          .where(status: counted_statuses)
          .count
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
      slot_available_at = EmailRateSlot.peek_available_at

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
        sufficient_headroom_for_held: sufficient_for_held,
        rate_slot_available_at: slot_available_at
      }
    end
  end
end

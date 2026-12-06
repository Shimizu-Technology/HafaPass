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

    def record_enqueue_failure(delivery, error)
      return unless delivery&.persisted?

      delivery.update(status: :failed, failed_at: Time.current, last_error: "#{error.class}: #{error.message}".first(1000))
    rescue StandardError => tracking_error
      Rails.logger.error("[RosterMailPacer] Unable to record enqueue failure: #{tracking_error.class}")
    end

    def quota_status(event: nil, now: Time.current)
      daily_quota = Config.mail_daily_quota_limit
      sent_last_24h = MessageDelivery.where(channel: "email")
        .where("COALESCE(sent_at, provider_attempted_at, created_at) >= ?", now - 24.hours)
        .where(status: [:queued, :sent, :delivered, :delayed, :bounced, :complained])
        .count
      remaining_headroom = [daily_quota - sent_last_24h, 0].max
      spacing_seconds = EmailRateSlot.bulk_transactional_spacing_seconds
      held_count = event ? RosterParticipantTicket.where(event_id: event.id, status: "active", confirmation_state: "held").count : 0
      slot_available_at = EmailRateSlot.peek_available_at

      {
        mail_release_enabled: Config.mail_release_enabled?,
        provider_configured: EmailService.configured?,
        min_spacing_seconds: spacing_seconds,
        max_requests_per_second: (1.0 / spacing_seconds).round(2),
        daily_quota_limit: daily_quota,
        sent_or_queued_last_24h: sent_last_24h,
        remaining_daily_headroom: remaining_headroom,
        held_pending_release: held_count,
        sufficient_headroom_for_held: remaining_headroom >= held_count,
        rate_slot_available_at: slot_available_at
      }
    end
  end
end

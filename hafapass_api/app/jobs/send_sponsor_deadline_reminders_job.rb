# frozen_string_literal: true

class SendSponsorDeadlineRemindersJob < ApplicationJob
  BATCH_SIZE = 200

  Result = Data.define(:packages_checked, :enqueued, :skipped, :failed)

  queue_as :default
  limits_concurrency to: 1, key: ->(*_args) { "all" }, duration: 10.minutes, group: name

  def perform(at: Time.current)
    unless Sponsors::DeadlineReminders.enabled?
      Rails.logger.info("[SponsorDeadlineReminders] skipped=true reason=disabled")
      return Result.new(packages_checked: 0, enqueued: 0, skipped: 0, failed: 0)
    end

    package_ids = Sponsors::DeadlineReminders.due(at: at).limit(BATCH_SIZE).pluck(:id)
    enqueued = 0
    skipped = 0
    failed = 0
    package_ids.each do |package_id|
      outcome, delivery = Sponsors::DeadlineReminders.journal!(package_id, at: at)
      if outcome != :journaled
        skipped += 1
        next
      end

      # Sent after commit. A lost enqueue leaves the row queued for RuntimeRecoveryJob.
      if delivery.previously_new_record? && delivery.queued?
        MessageDeliveryJob.perform_later(delivery.id)
        enqueued += 1
      else
        # A reused journal entry or a privacy-suppressed row sends nothing new.
        skipped += 1
      end
    rescue StandardError => e
      failed += 1
      Rails.logger.error("[SponsorDeadlineReminders] failed package_id=#{package_id} error=#{e.class}")
      Sentry.capture_exception(e, extra: { sponsor_package_id: package_id }) if defined?(Sentry)
    end

    result = Result.new(packages_checked: package_ids.size, enqueued: enqueued, skipped: skipped, failed: failed)
    Rails.logger.info(
      "[SponsorDeadlineReminders] packages_checked=#{result.packages_checked} enqueued=#{result.enqueued} " \
      "skipped=#{result.skipped} failed=#{result.failed}"
    )
    result
  end
end

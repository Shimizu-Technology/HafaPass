# frozen_string_literal: true

class EventNoticeDispatch < ApplicationRecord
  belongs_to :event_change, optional: true
  belongs_to :event_update, optional: true

  after_create_commit :enqueue_dispatch

  def enqueue_dispatch
    job = dispatch_at.future? ? DispatchEventNoticeJob.set(wait_until: dispatch_at) : DispatchEventNoticeJob
    job.perform_later(id)
  rescue StandardError => error
    # Recovery reads the committed outbox if the queue is unavailable.
    Rails.logger.error("[EventNoticeDispatch] Queue unavailable dispatch=#{id}: #{error.class}")
  end
end

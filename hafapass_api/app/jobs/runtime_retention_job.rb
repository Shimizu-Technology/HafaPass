# frozen_string_literal: true

class RuntimeRetentionJob < ApplicationJob
  queue_as :low

  def perform
    RuntimeThrottleBucket.where("expires_at < ?", 1.day.ago).delete_all
    WebhookRejectionCount.where("bucket_started_at < ?", 7.days.ago).delete_all
    RuntimeExecution.where("last_succeeded_at < ?", 7.days.ago).delete_all
    cutoff = 7.days.ago
    expired_waiting_room_entries = CheckoutWaitingRoomEntry.where(created_at: ...cutoff)
      .where("COALESCE(last_seen_at, created_at) < ? AND (expires_at IS NULL OR expires_at < ?)", cutoff, cutoff)
    expired_waiting_room_entries.in_batches(of: 1_000).delete_all
    SolidQueue::Job.clear_finished_in_batches(finished_before: 1.day.ago) if RuntimeConfiguration.solid_queue?
  end
end

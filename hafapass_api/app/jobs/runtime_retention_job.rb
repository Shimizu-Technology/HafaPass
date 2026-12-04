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
    prune_expired_door_prompts
    SolidQueue::Job.clear_finished_in_batches(finished_before: 1.day.ago) if RuntimeConfiguration.solid_queue?
  end

  private

  def prune_expired_door_prompts
    rule = DataRetention.schedule.fetch("door_id_prompts")
    expired = DoorIdPrompt.unconsumed.where(rule.fetch("trigger") => ...Admissions::LegacyIdPrompt.prune_before(Time.current))
    expired.in_batches(of: DataRetention::BATCH_SIZE) do |batch|
      LegalHold.with_retention_lock do
        ticket_ids = Ticket.where(id: batch.select(:ticket_id)).order(:id).lock("FOR SHARE SKIP LOCKED").pluck(:id)
        prompts = batch.where(ticket_id: ticket_ids).order(:id).lock("FOR UPDATE SKIP LOCKED")
          .preload(:event, { ticket: :order }, scanner_device: :user)
        ids = prompts.reject(&:protected_from_pruning?).map(&:id)
        expired.where(id: ids).delete_all
      end
    end
  end
end

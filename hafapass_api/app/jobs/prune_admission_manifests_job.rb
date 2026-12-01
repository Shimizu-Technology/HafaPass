# frozen_string_literal: true

class PruneAdmissionManifestsJob < ApplicationJob
  queue_as :low
  limits_concurrency to: 1, key: ->(*_args) { "all" }, duration: 10.minutes, group: name

  def perform(at: Time.current, batch_size: Admissions::ManifestPruner::BATCH_SIZE,
    max_deletions: Admissions::ManifestPruner::MAX_DELETIONS_PER_RUN)
    result = Admissions::ManifestPruner.call(at: at, batch_size: batch_size, max_deletions: max_deletions)
    Rails.logger.info(
      "[AdmissionManifestRetention] deleted=#{result.deleted} events_checked=#{result.events_checked} " \
      "batches=#{result.batches} reached_limit=#{result.reached_limit}"
    )
    result
  end
end

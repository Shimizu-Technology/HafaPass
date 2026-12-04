# frozen_string_literal: true

class ReapRosterImportTempFilesJob < ApplicationJob
  queue_as :low
  limits_concurrency to: 1, key: ->(*_args) { "all" }, duration: 5.minutes, group: name

  def perform(at: Time.current, max_age_seconds: RosterImports::Config::ORPHAN_TEMP_MAX_AGE.to_i)
    result = RosterImports::OrphanTempReaper.call(at: at, max_age: max_age_seconds.seconds)
    Rails.logger.info(
      "[RosterImportTempReaper] scanned=#{result.scanned} reaped=#{result.reaped} skipped_active=#{result.skipped_active}"
    )
    result
  end
end

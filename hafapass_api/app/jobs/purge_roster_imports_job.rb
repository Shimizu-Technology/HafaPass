# frozen_string_literal: true

class PurgeRosterImportsJob < ApplicationJob
  queue_as :low
  limits_concurrency to: 1, key: ->(*_args) { "all" }, duration: 10.minutes, group: name

  def perform(at: Time.current, event_id: nil, max_previews: RosterImports::Purger::MAX_PREVIEWS_PER_RUN)
    dry_run = !RosterImports::Config.purge_enabled?
    result = RosterImports::Purger.call(at: at, dry_run: dry_run, event_id: event_id, max_previews: max_previews)
    Rails.logger.info(
      "[RosterImportRetention] dry_run=#{result.dry_run} events_checked=#{result.events_checked} " \
      "eligible_expired=#{result.eligible_expired_previews} eligible_deadline=#{result.eligible_deadline_previews} " \
      "eligible_rows=#{result.eligible_rows} purged_expired=#{result.purged_expired_previews} " \
      "purged_deadline=#{result.purged_deadline_previews} purged_rows=#{result.purged_rows} " \
      "deferred=#{result.deferred_scopes.size} reached_limit=#{result.reached_limit}"
    )
    result
  end
end

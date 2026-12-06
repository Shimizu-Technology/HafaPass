# frozen_string_literal: true

class PurgeRosterImportsJob < ApplicationJob
  queue_as :low
  limits_concurrency to: 1, key: ->(*_args) { "all" }, duration: 10.minutes, group: name
  retry_on ActiveJob::EnqueueError, SolidQueue::Job::EnqueueError, wait: 30.seconds, attempts: 3

  def perform(at: nil, event_id: nil, max_previews: nil, cursor: nil)
    effective_at = at || Time.current
    # Non-destructive terminal expiry of stale/paused commit runs runs even when
    # ROSTER_IMPORT_PURGE_ENABLED is off (dry-run default) so expired paused runs
    # never permanently block future commits.
    RosterImports::RunControl.expire_stale_runs!(at: effective_at, event_id: event_id)

    dry_run = !RosterImports::Config.purge_enabled?
    result = RosterImports::Purger.call(
      at: effective_at, dry_run: dry_run, event_id: event_id, cursor: cursor,
      max_previews: max_previews || RosterImports::Purger::MAX_PREVIEWS_PER_RUN
    )
    Rails.logger.info(
      "[RosterImportRetention] dry_run=#{result.dry_run} events_checked=#{result.events_checked} " \
      "eligible_expired=#{result.eligible_expired_previews} eligible_deadline=#{result.eligible_deadline_previews} " \
      "eligible_rows=#{result.eligible_rows} purged_expired=#{result.purged_expired_previews} " \
      "purged_deadline=#{result.purged_deadline_previews} purged_rows=#{result.purged_rows} " \
      "deferred=#{result.deferred_scopes.size} reached_limit=#{result.reached_limit}"
    )

    # Explicit clock and budget overrides are for a single bounded invocation.
    # A scheduled sweep queues only internal IDs and rereads the switch each time.
    if !dry_run && at.nil? && max_previews.nil? && result.next_cursor
      options = { cursor: result.next_cursor }
      options[:event_id] = result.next_cursor.first if event_id.present?
      continuation = self.class.new(**options)
      # Retention continuations run as system work without inheriting request details.
      continuation.audit_context = {}
      raise ActiveJob::EnqueueError, "Roster purge continuation enqueue failed" unless continuation.enqueue
    end

    result
  end
end

# frozen_string_literal: true

module RosterImports
  # Bounded, event-scoped purge for roster import staging and event-deadline rows.
  # Completely independent of DataRetention.destructive_enabled? and never calls
  # PrivacyRequestProcessor#execute_deletion!. Defaults to dry-run unless
  # ROSTER_IMPORT_PURGE_ENABLED=true is explicitly set.
  class Purger
    MAX_PREVIEWS_PER_RUN = 200
    DEFER_RECHECK_INTERVAL = 24.hours

    Result = Data.define(
      :dry_run,
      :events_checked,
      :eligible_expired_previews,
      :eligible_deadline_previews,
      :eligible_rows,
      :purged_expired_previews,
      :purged_deadline_previews,
      :purged_rows,
      :deferred_scopes,
      :reached_limit
    )

    def self.call(**)
      new(**).call
    end

    def initialize(at: Time.current, dry_run: !Config.purge_enabled?, event_id: nil, max_previews: MAX_PREVIEWS_PER_RUN)
      @at = at
      @dry_run = dry_run == true
      @event_id = event_id
      @max_previews = Integer(max_previews)
      raise ArgumentError, "max_previews must be positive" unless @max_previews.positive?
    end

    def call
      events_checked = 0
      eligible_expired = 0
      eligible_deadline = 0
      eligible_rows = 0
      purged_expired = 0
      purged_deadline = 0
      purged_rows = 0
      deferred_scopes = []
      processed_previews = 0
      reached_limit = false

      candidate_event_ids.each do |eid|
        event = Event.find_by(id: eid)
        next unless event

        events_checked += 1
        outcome = process_event(event: event, remaining: max_previews - processed_previews)

        if outcome[:deferred]
          deferred_scopes.concat(Array(outcome[:deferred]))
        end

        eligible_expired += outcome[:eligible_expired]
        eligible_deadline += outcome[:eligible_deadline]
        eligible_rows += outcome[:eligible_rows]
        purged_expired += outcome[:purged_expired]
        purged_deadline += outcome[:purged_deadline]
        purged_rows += outcome[:purged_rows]
        processed_previews += outcome[:processed_previews]

        if processed_previews >= max_previews
          reached_limit = true
          break
        end
      end

      Result.new(
        dry_run: dry_run,
        events_checked: events_checked,
        eligible_expired_previews: eligible_expired,
        eligible_deadline_previews: eligible_deadline,
        eligible_rows: eligible_rows,
        purged_expired_previews: purged_expired,
        purged_deadline_previews: purged_deadline,
        purged_rows: purged_rows,
        deferred_scopes: deferred_scopes,
        reached_limit: reached_limit
      )
    end

    private

    attr_reader :at, :dry_run, :event_id, :max_previews

    def candidate_event_ids
      scope = RosterImportPreview.where("roster_deadline_at <= ?", at)
        .or(RosterImportPreview.where(staging_purged_at: nil).where("expires_at <= ?", at))
      scope = scope.where(event_id: event_id) if event_id.present?
      scope.distinct.order(:event_id).pluck(:event_id)
    end

    def process_event(event:, remaining:)
      # Lock order per design-athlete-import.md §5:
      # LegalHold.with_retention_lock -> Organization (FOR NO KEY UPDATE) -> Event (FOR NO KEY UPDATE)
      # Takes no Order, Ticket, or Delivery locks.
      LegalHold.with_retention_lock(organization_id: event.organization_id) do
        locked_org = Organization.lock("FOR NO KEY UPDATE").find(event.organization_id)
        locked_event = Event.lock("FOR NO KEY UPDATE").find(event.id)

        if LegalHoldGuard.event_scope_held?(organization: locked_org, event: locked_event)
          return {
            deferred: [{
              organization_id: locked_org.id,
              event_id: locked_event.id,
              reason_code: "legal_hold",
              next_check_at: (at + DEFER_RECHECK_INTERVAL).iso8601
            }],
            eligible_expired: 0,
            eligible_deadline: 0,
            eligible_rows: 0,
            purged_expired: 0,
            purged_deadline: 0,
            purged_rows: 0,
            processed_previews: 0
          }
        end

        held_emails = LegalHoldGuard.active_buyer_email_holds
        deferred = []

        deadline_candidates = RosterImportPreview.where(event_id: locked_event.id)
          .where("roster_deadline_at <= ?", at)
          .order(:id)
          .limit(remaining)
          .lock("FOR UPDATE")
          .to_a

        deadline_previews = []
        deadline_candidates.each do |preview|
          if LegalHoldGuard.preview_email_held?(preview, held_emails)
            deferred << {
              organization_id: locked_org.id,
              event_id: locked_event.id,
              preview_id: preview.id,
              reason_code: "legal_hold",
              next_check_at: (at + DEFER_RECHECK_INTERVAL).iso8601
            }
          else
            deadline_previews << preview
          end
        end

        deadline_ids = deadline_previews.map(&:id)
        deferred_ids = deferred.filter_map { |d| d[:preview_id] }
        remaining_after_deadline = [remaining - deadline_candidates.size, 0].max

        expired_candidates = if remaining_after_deadline.positive?
          RosterImportPreview.where(event_id: locked_event.id, staging_purged_at: nil)
            .where("expires_at <= ?", at)
            .where.not(id: deadline_ids + deferred_ids)
            .order(:id)
            .limit(remaining_after_deadline)
            .lock("FOR UPDATE")
            .to_a
        else
          []
        end

        expired_previews = []
        expired_candidates.each do |preview|
          if LegalHoldGuard.preview_email_held?(preview, held_emails)
            deferred << {
              organization_id: locked_org.id,
              event_id: locked_event.id,
              preview_id: preview.id,
              reason_code: "legal_hold",
              next_check_at: (at + DEFER_RECHECK_INTERVAL).iso8601
            }
          else
            expired_previews << preview
          end
        end

        deadline_row_count = deadline_ids.empty? ? 0 : RosterImportRow.where(roster_import_preview_id: deadline_ids).count
        expired_ids = expired_previews.map(&:id)
        expired_row_count = expired_ids.empty? ? 0 : RosterImportRow.where(roster_import_preview_id: expired_ids).count

        result = {
          deferred: deferred.empty? ? nil : deferred,
          eligible_expired: expired_previews.size,
          eligible_deadline: deadline_previews.size,
          eligible_rows: deadline_row_count + expired_row_count,
          purged_expired: 0,
          purged_deadline: 0,
          purged_rows: 0,
          processed_previews: deadline_previews.size + expired_previews.size
        }

        return result if dry_run || result[:processed_previews].zero?

        unless expired_ids.empty?
          deleted_expired_rows = RosterImportRow.where(roster_import_preview_id: expired_ids).delete_all
          RosterImportPreview.where(id: expired_ids).update_all(
            status: "expired",
            staging_purged_at: at,
            total_rows: 0,
            ready_count: 0,
            repeated_count: 0,
            excluded_count: 0,
            review_count: 0,
            invalid_count: 0,
            no_email_count: 0,
            updated_at: at
          )
          result[:purged_expired] = expired_ids.size
          result[:purged_rows] += deleted_expired_rows
        end

        unless deadline_ids.empty?
          deleted_deadline_rows = RosterImportRow.where(roster_import_preview_id: deadline_ids).delete_all
          deleted_deadline_previews = RosterImportPreview.where(id: deadline_ids).delete_all
          result[:purged_deadline] = deleted_deadline_previews
          result[:purged_rows] += deleted_deadline_rows
        end

        AuditLogger.record!(
          action: "roster_import.retention_purged",
          auditable: locked_event,
          actor: nil,
          organization: locked_org,
          event: locked_event,
          metadata: {
            purged_expired_previews: result[:purged_expired],
            purged_deadline_previews: result[:purged_deadline],
            purged_rows: result[:purged_rows]
          }
        )

        result
      end
    end
  end
end

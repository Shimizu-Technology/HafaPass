# frozen_string_literal: true

module RosterImports
  # Bounded, event-scoped purge for roster import staging and event-deadline rows.
  # Completely independent of DataRetention.destructive_enabled? and never calls
  # PrivacyRequestProcessor#execute_deletion!. Defaults to dry-run unless
  # ROSTER_IMPORT_PURGE_ENABLED=true is explicitly set.
  class Purger
    MAX_PREVIEWS_PER_RUN = 200
    MAX_INSPECTED_PER_RUN = 1_000
    MAX_INSPECT_MULTIPLIER = 10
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
      :reached_limit,
      :next_cursor
    )

    def self.call(**)
      new(**).call
    end

    def initialize(at: Time.current, dry_run: !Config.purge_enabled?, event_id: nil,
      max_previews: MAX_PREVIEWS_PER_RUN, max_inspected: nil, cursor: nil)
      @at = at
      @dry_run = dry_run == true
      @event_id = event_id
      @after_event_id, @after_preview_id, @through_preview_id = cursor
      @max_previews = Integer(max_previews)
      raise ArgumentError, "max_previews must be positive" unless @max_previews.positive?

      default_inspected = [@max_previews * MAX_INSPECT_MULTIPLIER, MAX_INSPECTED_PER_RUN].max
      @max_inspected = max_inspected.nil? ? default_inspected : Integer(max_inspected)
      raise ArgumentError, "max_inspected must be at least max_previews" unless @max_inspected >= @max_previews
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
      inspected_previews = 0
      candidates = candidate_scope
      # Bound the sweep even when new previews are created while jobs are queued.
      through_id = through_preview_id || candidates.maximum(:id) || 0
      candidates = candidates.where(id: ..through_id)
      position = [after_event_id, after_preview_id]
      pending = after_cursor(candidates, position)
      event_ids = pending.distinct.order(:event_id).limit(max_inspected).pluck(:event_id)

      event_ids.each do |eid|
        event = Event.find_by(id: eid)
        # A missing or scope-held event advances past the whole event this sweep.
        position = [eid, through_id]
        next unless event

        events_checked += 1
        outcome = process_event(
          event: event,
          candidates: pending,
          remaining: max_previews - processed_previews,
          remaining_inspections: max_inspected - inspected_previews
        )
        next unless outcome

        position = [eid, outcome[:last_inspected_id]] if outcome[:last_inspected_id]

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
        inspected_previews += outcome[:inspected_previews]

        break if processed_previews >= max_previews || inspected_previews >= max_inspected
      end

      next_cursor = [*position, through_id] if event_ids.any? && after_cursor(candidates, position).exists?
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
        reached_limit: processed_previews >= max_previews || next_cursor.present?,
        next_cursor: next_cursor
      )
    end

    private

    attr_reader :at, :dry_run, :event_id, :max_previews, :max_inspected,
      :after_event_id, :after_preview_id, :through_preview_id

    def candidate_scope
      previews = RosterImportPreview.all
      scope = previews.past_roster_deadline(at)
        .or(previews.expired_staging(at))
        .or(previews.where(event_id: potentially_ended_events(at - Config::ROSTER_DEADLINE_AFTER_EVENT)))
        .or(previews.unpurged.where(event_id: potentially_ended_events(at)))
      event_id.present? ? scope.where(event_id: event_id) : scope
    end

    def potentially_ended_events(cutoff)
      # A pass-only event may use starts_at instead of its configured ends_at.
      # Use indexed roster deadlines plus this candidate superset and recheck
      # the actual effective end once the event is locked.
      Event.where("COALESCE(ends_at, starts_at) <= ?", cutoff)
        .or(Event.where(id: TicketType.where(is_pass: true).select(:event_id)).where("starts_at <= ?", cutoff))
        .select(:id)
    end

    def after_cursor(scope, position)
      return scope unless position.first

      scope.where("(event_id, id) > (?, ?)", *position)
    end

    def build_deferred_scope(organization_id:, event_id:, preview_id: nil, reason_code: "legal_hold")
      {
        organization_id: organization_id,
        event_id: event_id,
        preview_id: preview_id,
        reason_code: reason_code,
        next_check_at: (at + DEFER_RECHECK_INTERVAL).iso8601
      }.compact
    end

    def process_event(event:, candidates:, remaining:, remaining_inspections:)
      # Lock order per design-athlete-import.md §5 and docs/LOCKING.md:
      # LegalHold.with_retention_lock -> Organization (FOR NO KEY UPDATE) -> Event (FOR NO KEY UPDATE)
      # -> candidate RosterImportPreview rows (FOR UPDATE, strictly ascending ID across all modes).
      # Takes no Order, Ticket, or Delivery locks.
      LegalHold.with_retention_lock(organization_id: event.organization_id) do
        locked_org = Organization.lock("FOR NO KEY UPDATE").find_by(id: event.organization_id)
        next unless locked_org

        locked_event = Event.lock("FOR NO KEY UPDATE").find_by(id: event.id, organization_id: locked_org.id)
        next unless locked_event

        if LegalHoldGuard.event_scope_held?(organization: locked_org, event: locked_event)
          return {
            deferred: [build_deferred_scope(organization_id: locked_org.id, event_id: locked_event.id)],
            eligible_expired: 0,
            eligible_deadline: 0,
            eligible_rows: 0,
            purged_expired: 0,
            purged_deadline: 0,
            purged_rows: 0,
            processed_previews: 0,
            inspected_previews: 0
          }
        end

        held_emails = LegalHoldGuard.active_buyer_email_holds
        event_end = Config.event_end_anchor(locked_event)
        deferred = []
        deadline_previews = []
        expired_previews = []
        inspected = 0
        last_seen_id = nil

        base_candidates = candidates.where(event_id: locked_event.id, organization_id: locked_org.id).order(:id)

        # Acquire preview locks in strictly ascending ID order across both deadline
        # and draft-expiry modes. Held previews consume only the inspection budget.
        while (deadline_previews.size + expired_previews.size) < remaining && inspected < remaining_inspections
          eligible_needed = remaining - (deadline_previews.size + expired_previews.size)
          slice_limit = [eligible_needed, remaining_inspections - inspected].min
          break if slice_limit <= 0

          slice = base_candidates.where("id > ?", last_seen_id || 0)
            .limit(slice_limit)
            .lock("FOR UPDATE")
            .to_a
          break if slice.empty?

          slice.each do |preview|
            last_seen_id = preview.id
            inspected += 1

            past_deadline = preview.effective_roster_deadline_at(event_end: event_end) <= at
            staging_expired = preview.staging_purged_at.nil? && preview.effective_expires_at(event_end: event_end) <= at
            next unless past_deadline || staging_expired

            if LegalHoldGuard.preview_email_held?(preview, held_emails)
              deferred << build_deferred_scope(
                organization_id: locked_org.id,
                event_id: locked_event.id,
                preview_id: preview.id
              )
            elsif past_deadline
              deadline_previews << preview
            else
              expired_previews << preview
            end
          end

          break if slice.size < slice_limit
        end

        deadline_ids = deadline_previews.map(&:id)
        expired_ids = expired_previews.map(&:id)
        deadline_row_count = deadline_ids.empty? ? 0 : RosterImportRow.where(roster_import_preview_id: deadline_ids).count
        expired_row_count = expired_ids.empty? ? 0 : RosterImportRow.where(roster_import_preview_id: expired_ids).count

        result = {
          deferred: deferred.empty? ? nil : deferred,
          eligible_expired: expired_previews.size,
          eligible_deadline: deadline_previews.size,
          eligible_rows: deadline_row_count + expired_row_count,
          purged_expired: 0,
          purged_deadline: 0,
          purged_rows: 0,
          processed_previews: deadline_previews.size + expired_previews.size,
          inspected_previews: inspected,
          last_inspected_id: last_seen_id
        }

        return result if dry_run || result[:processed_previews].zero?

        affected_preview_ids = expired_ids + deadline_ids
        unless affected_preview_ids.empty?
          active_runs = RosterCommitRun.active
            .where(roster_import_preview_id: affected_preview_ids)
            .order(:id)
            .lock("FOR UPDATE")
            .to_a
          active_runs.each do |run|
            run.update!(
              status: "expired",
              failure_code: "staging_expired",
              failure_message: "Preview staging expired before commit run completed.",
              lease_token: nil,
              lease_expires_at: nil,
              lease_epoch: run.lease_epoch + 1,
              completed_at: at
            )
            AuditLogger.record!(
              action: "roster_issuance.commit_expired",
              auditable: run,
              actor: nil,
              organization: locked_org,
              event: locked_event,
              metadata: {
                roster_commit_run_id: run.id,
                reason: "staging_expired",
                issued_count: run.issued_count,
                processed_count: run.processed_count
              }
            )
          end
        end

        unless expired_ids.empty?
          deleted_expired_rows = RosterImportRow.where(roster_import_preview_id: expired_ids).delete_all
          RosterImportPreview.where(id: expired_ids).update_all(
            status: "expired",
            staging_purged_at: at,
            total_rows: 0,
            ready_count: 0,
            repeated_count: 0,
            already_issued_count: 0,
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

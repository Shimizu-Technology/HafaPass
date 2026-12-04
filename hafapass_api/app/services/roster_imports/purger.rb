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
      :reached_limit
    )

    def self.call(**)
      new(**).call
    end

    def initialize(at: Time.current, dry_run: !Config.purge_enabled?, event_id: nil,
      max_previews: MAX_PREVIEWS_PER_RUN, max_inspected: nil)
      @at = at
      @dry_run = dry_run == true
      @event_id = event_id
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
      reached_limit = false

      candidate_event_ids.each do |eid|
        remaining = max_previews - processed_previews
        remaining_inspections = max_inspected - inspected_previews
        if remaining <= 0 || remaining_inspections <= 0
          reached_limit = true
          break
        end

        event = Event.find_by(id: eid)
        next unless event

        events_checked += 1
        outcome = process_event(
          event: event,
          remaining: remaining,
          remaining_inspections: remaining_inspections
        )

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

        if processed_previews >= max_previews || outcome[:reached_inspection_limit]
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

    attr_reader :at, :dry_run, :event_id, :max_previews, :max_inspected

    def candidate_event_ids
      scope = RosterImportPreview.where("roster_deadline_at <= ?", at)
        .or(RosterImportPreview.where(staging_purged_at: nil).where("expires_at <= ?", at))
      scope = scope.where(event_id: event_id) if event_id.present?
      scope.distinct.order(:event_id).pluck(:event_id)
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

    def process_event(event:, remaining:, remaining_inspections:)
      # Lock order per design-athlete-import.md §5 and docs/LOCKING.md:
      # LegalHold.with_retention_lock -> Organization (FOR NO KEY UPDATE) -> Event (FOR NO KEY UPDATE)
      # -> candidate RosterImportPreview rows (FOR UPDATE, strictly ascending ID across all modes).
      # Takes no Order, Ticket, or Delivery locks.
      LegalHold.with_retention_lock(organization_id: event.organization_id) do
        locked_org = Organization.lock("FOR NO KEY UPDATE").find(event.organization_id)
        locked_event = Event.lock("FOR NO KEY UPDATE").find(event.id)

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
            inspected_previews: 0,
            reached_inspection_limit: false
          }
        end

        held_emails = LegalHoldGuard.active_buyer_email_holds
        deferred = []
        deadline_previews = []
        expired_previews = []
        inspected = 0
        last_seen_id = 0
        reached_inspection_limit = false

        base_candidates = RosterImportPreview.where(event_id: locked_event.id)
          .where("roster_deadline_at <= ? OR (staging_purged_at IS NULL AND expires_at <= ?)", at, at)
          .order(:id)

        # Acquire preview locks in strictly ascending ID order across both deadline
        # and draft-expiry modes. Held previews are deferred without consuming the
        # eligible preview budget so held records cannot starve eligible work.
        while (deadline_previews.size + expired_previews.size) < remaining && inspected < remaining_inspections
          eligible_needed = remaining - (deadline_previews.size + expired_previews.size)
          slice_limit = [eligible_needed, remaining_inspections - inspected].min
          break if slice_limit <= 0

          slice = base_candidates.where("id > ?", last_seen_id)
            .limit(slice_limit)
            .lock("FOR UPDATE")
            .to_a
          break if slice.empty?

          slice.each do |preview|
            last_seen_id = preview.id
            inspected += 1

            if LegalHoldGuard.preview_email_held?(preview, held_emails)
              deferred << build_deferred_scope(
                organization_id: locked_org.id,
                event_id: locked_event.id,
                preview_id: preview.id
              )
            elsif preview.roster_deadline_at <= at
              deadline_previews << preview
            elsif preview.staging_purged_at.nil? && preview.expires_at <= at
              expired_previews << preview
            end
          end

          break if slice.size < slice_limit
        end

        if (deadline_previews.size + expired_previews.size) < remaining &&
            inspected >= remaining_inspections &&
            base_candidates.where("id > ?", last_seen_id).exists?
          reached_inspection_limit = true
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
          reached_inspection_limit: reached_inspection_limit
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

# frozen_string_literal: true

module RosterImports
  # Operator-only restore steps. The runbook requires a drained authoritative
  # source, verified evidence custody, and a disconnected same-lineage target.
  module RestoreReconciliation
    class Error < StandardError; end

    ACTION = "roster_import.staged_rows_erased"
    UUID = /\A[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\z/
    PLACEHOLDER_EMAIL_SUFFIXES = %w[.invalid @boxoffice.local].freeze

    module_function

    def export_evidence
      AuditLog.where(action: ACTION, outcome: "succeeded").order(:id)
        .pluck(:organization_id, :event_id, :metadata)
        .group_by { |_, _, metadata| metadata["erasure_operation_id"] }
        .map do |_, records|
          scope = records.map { |org_id, event_id, _| [org_id, event_id] }.uniq
          raise Error, "Erasure evidence has inconsistent scope" unless scope.one?

          organization_id, event_id = scope.first
          combined = IndividualEraser.evidence_from_chunks(records.map(&:last))
          raise Error, "Erasure evidence is incomplete" unless combined.fetch(:complete)

          combined.slice(:erasure_operation_id, :privacy_request_id, :erased_row_ids, :invalidated_preview_ids)
            .merge(organization_id: organization_id, event_id: event_id)
        end
    end

    def replay!(evidence, expected_database:, verified_hold_selectors: {})
      check_target!(expected_database)
      raise Error, "Disable scheduled roster purge during replay" if Config.purge_enabled?

      selector_map = normalize_verified_hold_selectors!(verified_hold_selectors)
      operations = validate_evidence!(evidence)
      operations.each { |entry| replay_operation!(entry, verified_hold_selectors: selector_map) }
      verify_operations!(operations)
      operations.size
    end

    def drain_and_verify!(evidence, expected_database:, at: Time.current, max_previews: Purger::MAX_PREVIEWS_PER_RUN)
      check_target!(expected_database)
      raise Error, "Roster purge requires separate authorization" unless Config.purge_enabled?

      operations = validate_evidence!(evidence)
      verify_operations!(operations)

      batches = 0
      cursor = nil
      deferred_count = 0
      loop do
        result = Purger.call(at: at, max_previews: max_previews, cursor: cursor)
        batches += 1
        deferred_count += result.deferred_scopes.size
        break unless result.next_cursor

        cursor = result.next_cursor
      end

      # A new dry run checks from the beginning and makes no writes. One
      # eligible preview anywhere is enough to refuse resume.
      cursor = nil
      loop do
        result = Purger.call(at: at, dry_run: true, max_previews: 1, cursor: cursor)
        if result.eligible_expired_previews.positive? || result.eligible_deadline_previews.positive?
          raise Error, "Eligible roster previews remain after the purge drain"
        end
        break unless result.next_cursor

        cursor = result.next_cursor
      end

      verify_operations!(operations)
      { erasure_operations: operations.size, purge_batches: batches, deferred_scopes: deferred_count }
    end

    def check_target!(expected_database)
      unless expected_database.present? && ActiveRecord::Base.connection.select_value("SELECT current_database()") == expected_database
        raise Error, "Restore database name does not match the verified target"
      end
      raise Error, "Restore reconciliation requires roster intake off" unless ENV[Config::INTAKE_ENV_FLAG] == "false"
    end

    def validate_evidence!(evidence)
      raise Error, "Restore evidence must be an array of operations" unless evidence.is_a?(Array)

      seen = Set.new
      evidence.map do |record|
        entry = record.is_a?(Hash) ? record.symbolize_keys : nil
        unless entry && UUID.match?(entry[:erasure_operation_id].to_s) && seen.add?(entry[:erasure_operation_id]) &&
            %i[organization_id event_id privacy_request_id].all? { |field| positive_id?(entry[field]) } &&
            %i[erased_row_ids invalidated_preview_ids].all? { |field| valid_ids?(entry[field]) }
          raise Error, "Restore evidence has an invalid or duplicate operation"
        end

        entry
      end
    end

    def replay_operation!(entry, verified_hold_selectors: {})
      LegalHold.with_retention_lock(organization_id: entry.fetch(:organization_id)) do
        privacy_case = PrivacyRequest.lock("FOR NO KEY UPDATE").find_by(id: entry.fetch(:privacy_request_id))
        organization = Organization.lock("FOR NO KEY UPDATE").find_by(id: entry.fetch(:organization_id))
        event = Event.lock("FOR NO KEY UPDATE").find_by(id: entry.fetch(:event_id))
        previews = RosterImportPreview.where(id: entry.fetch(:invalidated_preview_ids)).order(:id).lock.to_a
        target_rows = RosterImportRow.where(id: entry.fetch(:erased_row_ids))
        rows = target_rows.order(:id).lock.to_a

        verify_scope!(entry, event, previews, rows)
        changed_preview_ids = rows.map(&:roster_import_preview_id).to_set
        affected_previews = previews.select { |preview| preview.status == "previewed" || changed_preview_ids.include?(preview.id) }
        next if affected_previews.empty?

        unless privacy_case&.kind == "deletion" && privacy_case.verified_at.present?
          raise Error, "Restore erasure requires verified deletion privacy request ##{entry.fetch(:privacy_request_id)} to be restored before replay"
        end

        case_emails = resolve_case_hold_emails!(privacy_case, verified_hold_selectors: verified_hold_selectors)

        if LegalHoldGuard.subject_scope_held?(
          organization: organization,
          event: event,
          organization_id: entry.fetch(:organization_id),
          event_id: entry.fetch(:event_id),
          user_id: privacy_case.user_id,
          order_id: privacy_case.order_id,
          emails: case_emails,
          rows: rows
        )
          raise Error, "Restore erasure is blocked by an active hold"
        end

        raise Error, "Restore erasure scope changed" unless target_rows.delete_all == rows.size
        affected_previews.each do |preview|
          preview.status = "invalidated"
          preview.invalidated_at ||= Time.current
          preview.invalidation_reason ||= "individual_erasure"
          preview.revision += 1
          preview.recompute_counts!
        end
      end
    end

    def normalize_verified_hold_selectors!(verified_hold_selectors)
      return {} if verified_hold_selectors.nil?
      raise Error, "verified_hold_selectors must be a hash keyed by privacy_request_id" unless verified_hold_selectors.is_a?(Hash)

      verified_hold_selectors.each_with_object({}) do |(raw_id, raw_emails), result|
        id = Integer(raw_id.to_s.strip, 10, exception: false)
        raise Error, "verified_hold_selectors contains an invalid privacy_request_id" unless positive_id?(id)

        emails = usable_hold_emails(raw_emails)
        raise Error, "verified_hold_selectors for privacy request ##{id} must contain at least one non-placeholder email" if emails.empty?

        result[id] = (result.fetch(id, []) + emails).uniq
      end
    end

    def resolve_case_hold_emails!(privacy_case, verified_hold_selectors:)
      stored_verified = usable_hold_emails(privacy_case.verified_emails)
      stored_requester = usable_hold_email(privacy_case.requester_email)
      supplied = verified_hold_selectors[privacy_case.id] || []

      if stored_verified.empty? || stored_requester.nil?
        if supplied.empty?
          raise Error,
            "Restore erasure requires complete, un-scrubbed hold selectors for privacy request ##{privacy_case.id}; " \
            "supply independently preserved verified_hold_selectors or restore the pre-scrub case before replay"
        end
        return (stored_verified + [stored_requester].compact + supplied).uniq
      end

      (stored_verified + [stored_requester] + supplied).uniq
    end

    def usable_hold_emails(values)
      Array(values).filter_map { |value| usable_hold_email(value) }.uniq
    end

    def usable_hold_email(value)
      normalized = AliasDigest.normalize_contact_email(value)
      return nil if normalized.nil?
      return nil if PLACEHOLDER_EMAIL_SUFFIXES.any? { |suffix| normalized.end_with?(suffix) }

      normalized
    end

    def verify_scope!(entry, event, previews, rows)
      org_id = entry.fetch(:organization_id)
      event_id = entry.fetch(:event_id)
      preview_ids = previews.map(&:id).to_set
      unless (event.nil? || event.organization_id == org_id) &&
          previews.all? { |preview| preview.organization_id == org_id && preview.event_id == event_id } &&
          rows.all? { |row| row.event_id == event_id && preview_ids.include?(row.roster_import_preview_id) }
        raise Error, "Restore evidence IDs cross event or organization scope"
      end
    end

    def verify_operations!(operations)
      operations.each do |entry|
        event = Event.find_by(id: entry.fetch(:event_id))
        previews = RosterImportPreview.where(id: entry.fetch(:invalidated_preview_ids)).to_a
        rows = RosterImportRow.where(id: entry.fetch(:erased_row_ids)).to_a
        verify_scope!(entry, event, previews, rows)
        if rows.any? || previews.any? { |preview| preview.status == "previewed" }
          raise Error, "An erased roster row or active affected preview remains"
        end
      end
    end

    def valid_ids?(ids)
      ids.is_a?(Array) && ids.any? && ids.uniq.size == ids.size && ids.all? { |id| positive_id?(id) }
    end

    def positive_id?(id)
      id.is_a?(Integer) && id.positive?
    end
  end
end

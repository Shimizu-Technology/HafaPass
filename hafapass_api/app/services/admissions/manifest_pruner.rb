# frozen_string_literal: true

module Admissions
  # Prunes superseded, unreferenced door manifests after an event's retention
  # period has passed. Runs safely alongside a live door: never locks events,
  # organizations, users or scanner devices, and deletes in bounded batches
  # using FOR UPDATE SKIP LOCKED on admission_manifests only.
  class ManifestPruner
    BATCH_SIZE = 100
    MAX_DELETIONS_PER_RUN = 5_000

    Result = Data.define(:deleted, :events_checked, :batches, :reached_limit)

    def self.call(**)
      new(**).call
    end

    def initialize(at: Time.current, batch_size: BATCH_SIZE, max_deletions: MAX_DELETIONS_PER_RUN)
      @at = at
      @batch_size = Integer(batch_size)
      @max_deletions = Integer(max_deletions)
      raise ArgumentError, "batch_size must be positive" unless @batch_size.positive?
      raise ArgumentError, "max_deletions must be positive" unless @max_deletions.positive?
    end

    def call
      event_cutoff = retention_event_cutoff
      return Result.new(deleted: 0, events_checked: 0, batches: 0, reached_limit: false) unless event_cutoff

      recovery_cutoff = at - Admissions::JournalRecovery::MAX_AGE
      deleted = 0
      events_checked = 0
      batches = 0
      reached_limit = false

      candidate_event_ids(event_cutoff: event_cutoff, recovery_cutoff: recovery_cutoff).each_slice(100) do |event_id_slice|
        events = Event.where(id: event_id_slice)
          .includes(ticket_types: { ticket_type_included_events: :included_event })
          .order(:id)
          .to_a

        events.each do |event|
          end_anchor = event.effective_ends_at
          next if end_anchor.nil? || end_anchor > event_cutoff

          events_checked += 1
          next if event_legally_held?(event)

          event_result = prune_event(
            event: event,
            recovery_cutoff: recovery_cutoff,
            remaining: max_deletions - deleted
          )
          deleted += event_result[:deleted]
          batches += event_result[:batches]

          if deleted >= max_deletions
            reached_limit = true
            break
          end
        end

        break if reached_limit
      end

      Result.new(deleted: deleted, events_checked: events_checked, batches: batches, reached_limit: reached_limit)
    end

    private

    attr_reader :at, :batch_size, :max_deletions

    def retention_event_cutoff
      rule = DataRetention.schedule.dig("admission_manifests", "superseded_rule")
      return nil unless rule

      DataRetention.cutoff(rule.fetch("period"), at: at)
    end

    # Narrow candidates in SQL before reading legal holds, devices, or audit logs
    # so historical events with nothing prunable do zero per-event audit scans.
    def candidate_event_ids(event_cutoff:, recovery_cutoff:)
      conditions_sql, *conditions_binds = prunable_manifest_conditions(recovery_cutoff: recovery_cutoff)
      AdmissionManifest
        .joins(:event)
        .where(
          "COALESCE(events.ends_at, events.starts_at) <= ? OR " \
          "(events.starts_at <= ? AND EXISTS (" \
          "SELECT 1 FROM ticket_types WHERE ticket_types.event_id = events.id AND ticket_types.is_pass = true))",
          event_cutoff,
          event_cutoff
        )
        .where(
          "EXISTS (SELECT 1 FROM admission_manifests newer " \
          "WHERE newer.event_id = admission_manifests.event_id AND newer.version > admission_manifests.version)"
        )
        .where(conditions_sql, *conditions_binds)
        .distinct
        .order(:event_id)
        .pluck(:event_id)
    end

    def prune_event(event:, recovery_cutoff:, remaining:)
      latest_version = event.admission_manifests.maximum(:version)
      return { deleted: 0, batches: 0 } unless latest_version

      protection = protected_evidence_for(event, recovery_cutoff: recovery_cutoff)
      return { deleted: 0, batches: 0 } if protection[:skip_event]

      scope = event.admission_manifests
        .where("version < ?", latest_version)
        .expired_by(recovery_cutoff)
        .generated_by(recovery_cutoff)
      scope = scope.where.not(version: protection[:versions].to_a) if protection[:versions].any?
      scope = scope.where.not(digest: protection[:digests]) if protection[:digests].any?
      protection[:windows].each do |window_start, window_end|
        scope = scope.where.not("generated_at < ? AND expires_at > ?", window_end, window_start)
      end

      deleted = 0
      batches = 0
      last_id = 0

      while deleted < remaining
        limit = [batch_size, remaining - deleted].min
        batch_ids = scope.where("id > ?", last_id).order(:id).limit(limit).pluck(:id)
        break if batch_ids.empty?

        last_id = batch_ids.last
        batches += 1
        deleted += delete_batch(event: event, batch_ids: batch_ids, recovery_cutoff: recovery_cutoff)
      end

      { deleted: deleted, batches: batches }
    end

    def delete_batch(event:, batch_ids:, recovery_cutoff:)
      LegalHold.with_retention_lock(organization_id: event.organization_id) do
        return 0 if event_legally_held?(event)

        current_latest = event.admission_manifests.maximum(:version)
        return 0 unless current_latest

        conditions_sql, *conditions_binds = prunable_manifest_conditions(recovery_cutoff: recovery_cutoff)

        # Atomic batch delete: lock only the candidate manifest rows with
        # SKIP LOCKED (never events/organizations/users/scanner_devices) and
        # re-verify latest version, active recovery floor, device pointers,
        # active leases, admission actions, and rehearsal reviews in SQL.
        sql = AdmissionManifest.sanitize_sql_array([
          <<~SQL.squish,
            DELETE FROM admission_manifests
            WHERE id IN (
              SELECT id
              FROM admission_manifests
              WHERE id IN (?)
                AND event_id = ?
                AND version < ?
                AND #{conditions_sql}
              ORDER BY id
              FOR UPDATE SKIP LOCKED
            )
          SQL
          batch_ids,
          event.id,
          current_latest,
          *conditions_binds
        ])
        AdmissionManifest.connection.delete(sql, "AdmissionManifest Prune Batch")
      end
    end

    # Shared SQL filter used both to narrow candidate events before loading
    # audit evidence and to re-verify row eligibility atomically inside DELETE.
    def prunable_manifest_conditions(recovery_cutoff:)
      sql = <<~SQL.squish
        admission_manifests.expires_at <= ?
        AND admission_manifests.generated_at <= ?
        AND NOT EXISTS (
          SELECT 1 FROM scanner_devices
          WHERE scanner_devices.event_id = admission_manifests.event_id
            AND (
              (scanner_devices.last_manifest_version > 0 AND scanner_devices.last_manifest_version = admission_manifests.version)
              OR (scanner_devices.last_manifest_digest IS NOT NULL AND scanner_devices.last_manifest_digest = admission_manifests.digest)
            )
        )
        AND NOT EXISTS (
          SELECT 1 FROM scanner_devices
          WHERE scanner_devices.event_id = admission_manifests.event_id
            AND scanner_devices.status = ?
            AND scanner_devices.authorization_expires_at > ?
            AND (scanner_devices.revoked_at IS NULL OR scanner_devices.revoked_at > ?)
            AND admission_manifests.expires_at > COALESCE(scanner_devices.authorization_started_at, scanner_devices.created_at)
            AND admission_manifests.generated_at < scanner_devices.authorization_expires_at
        )
        AND NOT EXISTS (
          SELECT 1 FROM admission_actions
          WHERE admission_actions.event_id = admission_manifests.event_id
            AND admission_actions.manifest_version = admission_manifests.version
        )
        AND NOT EXISTS (
          SELECT 1 FROM event_day_rehearsal_reviews
          WHERE event_day_rehearsal_reviews.event_id = admission_manifests.event_id
            AND (
              event_day_rehearsal_reviews.manifest_results ->> 'version' = CAST(admission_manifests.version AS TEXT)
              OR event_day_rehearsal_reviews.manifest_results ->> 'digest' = admission_manifests.digest
            )
        )
      SQL
      [
        sql,
        recovery_cutoff,
        recovery_cutoff,
        ScannerDevice.statuses.fetch("active"),
        at,
        at
      ]
    end

    def protected_evidence_for(event, recovery_cutoff:)
      versions = Set.new
      digests = []
      windows = []

      devices = event.scanner_devices.select(
        :id, :status, :last_manifest_version, :last_manifest_digest,
        :authorization_started_at, :authorization_expires_at, :revoked_at, :created_at
      ).to_a

      devices.each do |device|
        versions << device.last_manifest_version if device.last_manifest_version.to_i.positive?
        digests << device.last_manifest_digest if device.last_manifest_digest.present?
        if device.effective?(at: at)
          window_start = device.authorization_started_at || device.created_at
          windows << [window_start, device.authorization_expires_at] if window_start && device.authorization_expires_at
        end
      end

      action_versions = event.admission_actions.where.not(manifest_version: nil).distinct.pluck(:manifest_version)
      versions.merge(action_versions)

      event.event_day_rehearsal_reviews.pluck(
        Arel.sql("manifest_results ->> 'version'"),
        Arel.sql("manifest_results ->> 'digest'")
      ).each do |version_raw, digest_raw|
        version = Integer(version_raw, exception: false)
        versions << version if version&.positive?
        digests << digest_raw if digest_raw.present?
      end
      digests.uniq!

      device_ids = devices.map(&:id)
      skip_event = collect_audit_recovery_evidence!(
        event: event,
        device_ids: device_ids,
        recovery_cutoff: recovery_cutoff,
        versions: versions,
        windows: windows
      )

      { versions: versions, digests: digests, windows: windows, skip_event: skip_event }
    end

    def collect_audit_recovery_evidence!(event:, device_ids:, recovery_cutoff:, versions:, windows:)
      scoped_audits = AuditLog.where(event_id: event.id)
      if device_ids.any?
        scoped_audits = scoped_audits.or(AuditLog.where(auditable_type: "ScannerDevice", auditable_id: device_ids))
      end

      # Protect any manifest download whose lease still overlaps JournalRecovery::MAX_AGE.
      legacy_cutoff = recovery_cutoff - Admissions::DeviceRegistrar::MAX_AUTHORIZATION
      download_rows = scoped_audits
        .where(action: "scanner_device.manifest_downloaded", retention_anonymized_at: nil)
        .pluck(
          :auditable_id,
          Arel.sql("after_data ->> 'manifest_version'"),
          Arel.sql("after_data ->> 'lease_expires_at'"),
          :occurred_at
        )

      download_rows.each do |auditable_id, version_raw, lease_raw, occurred_at|
        version = Integer(version_raw, exception: false)
        next unless version&.positive?

        if lease_raw.present?
          lease = parse_iso_time(lease_raw)
          versions << version if lease.nil? || lease > recovery_cutoff
        else
          # Legacy download without embedded lease snapshot: check preceding
          # scanner_device.authorized lease (matching JournalRecovery#evidence_for).
          lease_raw_from_auth = legacy_authorization_lease_raw(auditable_id: auditable_id, occurred_at: occurred_at)
          if lease_raw_from_auth.present?
            lease = parse_iso_time(lease_raw_from_auth)
            versions << version if lease.nil? || lease > recovery_cutoff
          elsif occurred_at.nil? || occurred_at > legacy_cutoff
            versions << version
          end
        end
      end

      # Protect manifests covered by any completed JournalRecovery audit record.
      recovery_rows = scoped_audits
        .where(action: "scanner_device.journal_recovered", retention_anonymized_at: nil)
        .pluck(:metadata, :after_data)

      recovery_rows.each do |metadata, after_data|
        meta = metadata.is_a?(Hash) ? metadata : {}
        after = after_data.is_a?(Hash) ? after_data : {}

        explicit_version = Integer(meta["manifest_version"] || after["manifest_version"], exception: false)
        versions << explicit_version if explicit_version&.positive?

        window_start_raw = meta["window_start"]
        window_end_raw = meta["window_end"]
        next if window_start_raw.blank? && window_end_raw.blank?

        window_start = parse_iso_time(window_start_raw)
        window_end = parse_iso_time(window_end_raw)
        return true if window_start.nil? || window_end.nil?

        windows << [window_start, window_end]
      end

      false
    end

    def legacy_authorization_lease_raw(auditable_id:, occurred_at:)
      return nil unless auditable_id && occurred_at

      AuditLog
        .where(auditable_type: "ScannerDevice", auditable_id: auditable_id, action: "scanner_device.authorized")
        .where("occurred_at <= ?", occurred_at)
        .order(:id)
        .last
        &.after_data
        &.fetch("authorization_expires_at", nil)
    end

    def parse_iso_time(value)
      return nil if value.blank?

      Time.iso8601(value.to_s)
    rescue ArgumentError, TypeError
      nil
    end

    def event_legally_held?(event)
      return false unless LegalHold.active.exists?

      if LegalHold.active.where(scope_type: "organization", scope_value: event.organization_id.to_s)
          .or(LegalHold.active.where(scope_type: "event", scope_value: event.id.to_s)).exists?
        return true
      end

      held_order_ids = LegalHold.active.where(scope_type: "order")
        .pluck(:scope_value).filter_map { |value| Integer(value, exception: false) }
      return true if held_order_ids.any? && Order.where(event_id: event.id, id: held_order_ids).exists?

      held_user_ids = LegalHold.active.where(scope_type: "user")
        .pluck(:scope_value).filter_map { |value| Integer(value, exception: false) }
      if held_user_ids.any?
        return true if Order.where(event_id: event.id, user_id: held_user_ids).exists? ||
          Ticket.where(event_id: event.id, holder_user_id: held_user_ids).exists? ||
          AdmissionManifest.where(event_id: event.id, generated_by_user_id: held_user_ids).exists?
      end

      held_emails = LegalHold.active.where(scope_type: "buyer_email").pluck(:scope_value).map(&:downcase)
      if held_emails.any?
        return true if Order.where(event_id: event.id).where("lower(buyer_email) IN (?)", held_emails).exists? ||
          Ticket.where(event_id: event.id)
            .where("lower(holder_email) IN (?) OR lower(attendee_email) IN (?)", held_emails, held_emails).exists?
      end

      false
    end
  end
end

# frozen_string_literal: true

module Admissions
  # An authorized manager attests to the physical gate record. Client clocks
  # cannot prove when an offline scan happened. Server-issued download/lease
  # evidence bounds the review; it does not make the journal tamper-proof.
  class JournalRecovery < Reconciler
    MAX_AGE = 48.hours
    WINDOW_FORMAT = /\A\d{4}-\d{2}-\d{2}T(\d{2}):(\d{2}):(\d{2})(?:\.\d+)?(?:Z|[+-](\d{2}):(\d{2}))\z/

    def self.call(**)
      AuditContext.set(fail_open: false) { new(**).call }
    end

    def initialize(reason:, window_start:, window_end:, **options)
      super(**options)
      @reason = reason.to_s.strip
      @window_start = parse_window(window_start)
      @window_end = parse_window(window_end)
    end

    def call
      AdmissionAction.transaction do
        lock_admission_context!
        results = super(initialize_cutoff: false)
        # Required privileged audit: failure rolls back check-ins, actions and
        # sequence updates together. Normal door scanning remains fail-open.
        AuditLogger.record!(action: "scanner_device.journal_recovered", auditable: device,
          actor: actor, organization: device.organization, event: device.event, request: request,
          metadata: { reason: @reason, window_start: @window_start.iso8601(6),
            window_end: @window_end.iso8601(6), entry_count: results.size,
            original_user_id: device.user_id, action_uuids: results.map { |result| result.action.action_uuid } })
        results
      end
    end

    private

    def parse_window(value)
      string = value.to_s
      parts = WINDOW_FORMAT.match(string)
      unless parts && parts[1].to_i < 24 && parts[2].to_i < 60 && parts[3].to_i < 60 &&
          parts[4].to_i < 24 && parts[5].to_i < 60
        raise SyncError, "Review requires an explicit ISO-8601 historical window"
      end

      Date.iso8601(string.first(10)) # Time.iso8601 alone normalizes invalid calendar dates.
      Time.iso8601(string)
    rescue ArgumentError
      raise SyncError, "Review requires an explicit ISO-8601 historical window"
    end

    def validate_authorization!
      %i[scan manage_staff manage_attendees].each do |permission|
        unless OrganizationAuthorization.allowed?(user: actor, organization: device.organization,
            permission: permission, event: device.event)
          raise SyncError, "Current event manager authority is required for journal recovery"
        end
      end
    end

    def validate_batch!
      super
      unless @reason.length.between?(12, 500)
        raise SyncError, "Describe the independently reviewed gate evidence (12–500 characters)"
      end
      unless @window_start >= Time.current - MAX_AGE && @window_end <= Time.current &&
          @window_end > @window_start && @window_end - @window_start <= 24.hours
        raise SyncError, "Review window must be within the last 48 hours and at most 24 hours long"
      end
      normalized_actions.each do |input|
        unless %w[admit id_denied].include?(input[:kind]) && input[:source] == "offline"
          raise SyncError, "Recovery only accepts reviewed offline admissions and ID denials; reversals require normal manager controls"
        end
        validate_evidence!(input)
      end
    end

    def validate_evidence!(input)
      manifest = manifest_for(input.fetch(:manifest_version))
      raise SyncError, "No known manifest for this event" unless manifest

      evidence = evidence_for(manifest)
      occurred = input.fetch(:occurred_at)
      stop = [manifest.expires_at, device.revoked_at].compact.min
      last_authority_error = nil
      valid = occurred >= @window_start && occurred < @window_end && occurred >= manifest.generated_at &&
        occurred >= device.created_at && occurred < stop && evidence.any? do |downloaded, lease, download|
          next false unless occurred >= downloaded && occurred < lease

          @authorities ||= {}
          authority = @authorities[download.id] ||= HistoricalScanAuthority.new(device: device, download: download)
          begin
            authority.allowed?(at: occurred)
          rescue SyncError => e
            last_authority_error = e
            false
          end
        end
      unless valid
        raise last_authority_error if last_authority_error

        raise SyncError, "Scan is outside the reviewed server-issued device/manifest window; retain it for manual investigation"
      end

      entry = entries_for(manifest)[input[:ticket_id].to_i]
      unless entry && entry["state"] == "valid" && secure_equal?(entry["credential_hash"], input[:credential_hash])
        raise SyncError, "Recovery requires a ticket eligible in the known downloaded manifest"
      end
    end

    def evidence_for(manifest)
      @evidence ||= {}
      return @evidence[manifest.id] if @evidence.key?(manifest.id)

      # Only immutable download/lease evidence is cached for this batch. Each
      # action still checks its own clock, authority interval and ticket state.
      # Each audited version identifies an immutable signed row. Its digest
      # is checked against the submitted ID evidence during reconciliation.
      downloads = AuditLog.where(auditable: device, action: "scanner_device.manifest_downloaded")
        .where("after_data ->> 'manifest_version' = ?", manifest.version.to_s).order(:id)
      @evidence[manifest.id] = downloads.filter_map do |download|
        downloaded_at = Time.iso8601(download.after_data.fetch("downloaded_at"))
        lease = download.after_data["lease_expires_at"]
        # Legacy downloads did not snapshot the lease. Use the recorded grant
        # preceding that download, never today's renewed authorization.
        lease ||= AuditLog.where(auditable: device, action: "scanner_device.authorized")
          .where("occurred_at <= ?", download.occurred_at).order(:id).last&.after_data&.fetch("authorization_expires_at", nil)
        next unless lease

        [downloaded_at, Time.iso8601(lease), download]
      rescue KeyError, ArgumentError, TypeError
        nil
      end
    end

    def validate_replay!(existing, input)
      unless existing.ticket_id == input[:ticket_id].to_i && existing.manifest_version == input[:manifest_version] &&
          existing.occurred_at == input[:occurred_at]
        raise SyncError, "Recovery retry must preserve the original ticket, manifest and scan time"
      end
      super
    end

    # JournalRecovery already proves the immutable download/lease window and
    # HistoricalScanAuthority in validate_evidence! before entering reconcile.
    def device_lease_allows_scan?(_scan_time)
      true
    end

    def authorized_for_scan_at?(_scan_time, **)
      true
    end
  end
end

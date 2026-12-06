# frozen_string_literal: true

require "digest"

module RosterImports
  # Creates (or replays) a durable RosterCommitRun for a staged preview under the
  # Actor -> Organization -> Event -> Configuration -> Preview lock prefix, enforces
  # single active run per event, waiver separation, cutoff, and idempotency conflict
  # checks, then enqueues RosterCommitRunJob after commit.
  class CommitStarter
    class Error < StandardError
      attr_reader :code, :status

      def initialize(message, code: "commit_error", status: :unprocessable_entity)
        super(message)
        @code = code
        @status = status
      end
    end

    Result = Data.define(:run, :replayed)

    def self.call(**)
      new(**).call
    end

    def initialize(organization:, event:, preview:, actor:, idempotency_key:, expected_revision: nil,
      request: nil, at: nil, enqueue: true)
      @organization = organization
      @event = event
      @preview = preview
      @actor = actor
      @idempotency_key = idempotency_key.to_s
      @expected_revision = expected_revision.nil? ? nil : Integer(expected_revision.to_s, 10, exception: false)
      @request = request
      @at = at
      @enqueue = enqueue
    end

    def call
      ensure_prerequisites!

      key_digest = Digest::SHA256.hexdigest("roster-commit/#{event.id}/#{idempotency_key}")
      result = nil
      should_enqueue = false

      ActiveRecord::Base.transaction do
        locked_actor = User.lock("FOR NO KEY UPDATE").find(actor.id)
        locked_org = Organization.lock("FOR NO KEY UPDATE").find(organization.id)
        locked_event = Event.lock("FOR NO KEY UPDATE").find(event.id)

        unless locked_event.organization_id == locked_org.id
          raise Error.new("Event does not belong to this organization.", code: "tenant_mismatch", status: :not_found)
        end
        unless Authorization.can_issue?(user: locked_actor, organization: locked_org, event: locked_event)
          raise Error.new(
            "Only the organization owner or an event-authorized manager can commit roster issuance.",
            code: "forbidden",
            status: :forbidden
          )
        end

        locked_preview = RosterImportPreview.lock("FOR UPDATE").find_by(
          id: preview.id,
          event_id: locked_event.id,
          organization_id: locked_org.id
        )
        raise Error.new("Roster preview not found for this event.", code: "not_found", status: :not_found) unless locked_preview

        effective_revision = expected_revision || locked_preview.revision
        request_digest = Digest::SHA256.hexdigest(JSON.generate({
          event_id: locked_event.id,
          preview_id: locked_preview.id,
          preview_revision: effective_revision
        }))

        if (existing = RosterCommitRun.lock("FOR UPDATE").find_by(event_id: locked_event.id, idempotency_key_digest: key_digest))
          unless ActiveSupport::SecurityUtils.secure_compare(existing.request_digest, request_digest)
            raise Error.new(
              "Idempotency-Key was already used for a different roster commit request.",
              code: "idempotency_conflict",
              status: :conflict
            )
          end

          should_enqueue = existing.status == "queued"
          result = Result.new(run: existing, replayed: true)
          next
        end

        if expected_revision && locked_preview.revision != expected_revision
          raise Error.new(
            "Preview changed since it was loaded (expected revision #{expected_revision}, current #{locked_preview.revision}). Refresh and retry.",
            code: "revision_mismatch",
            status: :conflict
          )
        end

        config = RosterEventConfiguration.lock("FOR SHARE").find_by(event_id: locked_event.id)
        unless config
          raise Error.new("Configure the reserved roster ticket type and holds before committing.", code: "not_configured")
        end
        if config.paused?
          raise Error.new("Roster issuance is currently paused for this event.", code: "issuance_paused", status: :conflict)
        end

        now = at || Time.current
        event_end = Config.event_end_anchor(locked_event)
        if config.cutoff_passed?(at: now)
          raise Error.new("The roster issuance cutoff has passed for this event.", code: "issuance_cutoff_passed", status: :conflict)
        end
        unless locked_preview.active?(at: now, event_end: event_end)
          raise Error.new("This preview has expired or been invalidated. Upload a fresh CSV.", code: "preview_not_active", status: :conflict)
        end

        active_runs = RosterCommitRun.active.where(event_id: locked_event.id).order(:id).lock("FOR UPDATE").to_a
        active_runs.each do |active_run|
          RunControl.expire_if_stale_under_lock!(
            run: active_run,
            organization: locked_org,
            event: locked_event,
            at: now
          )
        end

        if active_runs.any?(&:active?)
          raise Error.new(
            "Another roster commit run is already active for this event.",
            code: "active_run_exists",
            status: :conflict
          )
        end

        if EventWaiver.where(event_id: locked_event.id, active: true, required: true).any? { |w| w.applies_to_ticket_type?(config.ticket_type_id) }
          raise Error.new(
            "An active required waiver applies to the reserved participant roster ticket type. Remove or scope the waiver to spectator ticket types before issuing.",
            code: "conflicting_required_waiver"
          )
        end

        ready_rows = locked_preview.rows.where(outcome: "ready").order(:row_number)
          .pluck(:id, :row_number)
        already_issued_rows = locked_preview.rows.where(outcome: "already_issued").order(:row_number)
          .pluck(:id, :row_number, :matched_participant_id)

        initial_status = ready_rows.empty? ? "completed" : "queued"
        run = RosterCommitRun.create!(
          organization: locked_org,
          event: locked_event,
          roster_import_preview: locked_preview,
          roster_event_configuration: config,
          inventory_allocation_id: config.bulk_inventory_allocation_id,
          initiated_by: locked_actor,
          idempotency_key_digest: key_digest,
          request_digest: request_digest,
          preview_revision: locked_preview.revision,
          status: initial_status,
          total_eligible_rows: ready_rows.size + already_issued_rows.size,
          processed_count: already_issued_rows.size,
          already_issued_count: already_issued_rows.size,
          started_at: initial_status == "completed" ? now : nil,
          completed_at: initial_status == "completed" ? now : nil
        )

        item_records = ready_rows.map do |row_id, row_number|
          {
            roster_commit_run_id: run.id,
            roster_import_row_id: row_id,
            event_id: locked_event.id,
            roster_participant_id: nil,
            row_number: row_number,
            status: "pending",
            reason_code: nil,
            processed_at: nil,
            created_at: now,
            updated_at: now
          }
        end

        already_issued_rows.each do |row_id, row_number, participant_id|
          item_records << {
            roster_commit_run_id: run.id,
            roster_import_row_id: row_id,
            event_id: locked_event.id,
            roster_participant_id: participant_id,
            row_number: row_number,
            status: "already_issued",
            reason_code: "already_issued",
            processed_at: now,
            created_at: now,
            updated_at: now
          }
        end

        item_records.each_slice(250) do |batch|
          RosterCommitRunItem.insert_all!(batch)
        end

        AuditLogger.record!(
          action: "roster_issuance.commit_queued",
          auditable: run,
          actor: locked_actor,
          organization: locked_org,
          event: locked_event,
          metadata: {
            preview_id: locked_preview.id,
            preview_revision: locked_preview.revision,
            total_eligible_rows: run.total_eligible_rows,
            pending_count: ready_rows.size,
            already_issued_count: already_issued_rows.size
          },
          request: request
        )

        should_enqueue = (initial_status == "queued")
        result = Result.new(run: run, replayed: false)
      end

      if @enqueue && should_enqueue
        RosterCommitRunJob.perform_later(result.run.id)
      end

      result
    rescue ActiveRecord::RecordNotUnique
      raise Error.new("A competing roster commit run is already active for this event.", code: "active_run_exists", status: :conflict)
    end

    private

    attr_reader :organization, :event, :preview, :actor, :idempotency_key, :expected_revision, :request, :at

    def ensure_prerequisites!
      unless Config.issuance_enabled?
        raise Config::FeatureDisabledError, "Roster ticket issuance is currently disabled for this environment."
      end
      if idempotency_key.blank?
        raise Error.new("Idempotency-Key header is required.", code: "idempotency_key_required", status: :bad_request)
      end
      if idempotency_key.bytesize > 255
        raise Error.new("Idempotency-Key is too long.", code: "idempotency_key_too_long")
      end
    end
  end
end

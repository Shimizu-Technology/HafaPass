# frozen_string_literal: true

module RosterImports
  # Operator pause and resume controls for an active RosterCommitRun.
  # Pausing leaves existing issued tickets valid and unfinished items pending.
  # Resuming a stock-paused run requires approved capacity to be restored on the
  # same reserved bulk hold first.
  class RunControl
    class Error < StandardError
      attr_reader :code, :status

      def initialize(message, code: "run_control_error", status: :unprocessable_entity)
        super(message)
        @code = code
        @status = status
      end
    end

    class << self
      def pause!(organization:, event:, run:, actor:, reason: nil, request: nil, at: nil)
        ensure_enabled!

        ActiveRecord::Base.transaction do
          locked_actor = User.lock("FOR NO KEY UPDATE").find(actor.id)
          locked_org = Organization.lock("FOR NO KEY UPDATE").find(organization.id)
          locked_event = Event.lock("FOR NO KEY UPDATE").find(event.id)
          authorize!(actor: locked_actor, organization: locked_org, event: locked_event)

          locked_run = RosterCommitRun.lock("FOR UPDATE").find_by(id: run.id, event_id: locked_event.id, organization_id: locked_org.id)
          raise Error.new("Commit run not found for this event.", code: "not_found", status: :not_found) unless locked_run
          unless %w[queued running].include?(locked_run.status)
            raise Error.new("Only queued or running commit runs can be paused.", code: "run_not_pausable", status: :conflict)
          end

          now = at || Time.current
          pause_reason = reason.to_s.strip.first(200).presence || "operator_paused"
          locked_run.recompute_progress_from_items!
          locked_run.update!(
            status: "paused_operator",
            paused_at: now,
            pause_reason: pause_reason,
            lease_token: nil,
            lease_expires_at: nil,
            lease_epoch: locked_run.lease_epoch + 1
          )

          AuditLogger.record!(
            action: "roster_issuance.commit_paused",
            auditable: locked_run,
            actor: locked_actor,
            organization: locked_org,
            event: locked_event,
            metadata: {
              pause_reason: pause_reason,
              issued_count: locked_run.issued_count,
              processed_count: locked_run.processed_count
            },
            request: request
          )

          locked_run
        end
      end

      def resume!(organization:, event:, run:, actor:, request: nil, at: nil, enqueue: true)
        ensure_enabled!

        resumed_run = nil
        ActiveRecord::Base.transaction do
          locked_actor = User.lock("FOR NO KEY UPDATE").find(actor.id)
          locked_org = Organization.lock("FOR NO KEY UPDATE").find(organization.id)
          locked_event = Event.lock("FOR NO KEY UPDATE").find(event.id)
          authorize!(actor: locked_actor, organization: locked_org, event: locked_event)

          config = RosterEventConfiguration.lock("FOR SHARE").find_by(event_id: locked_event.id)
          raise Error.new("Roster issuance is not configured for this event.", code: "not_configured") unless config
          if config.paused?
            raise Error.new("Resume event roster issuance before resuming this commit run.", code: "issuance_paused", status: :conflict)
          end

          locked_run = RosterCommitRun.lock("FOR UPDATE").find_by(id: run.id, event_id: locked_event.id, organization_id: locked_org.id)
          raise Error.new("Commit run not found for this event.", code: "not_found", status: :not_found) unless locked_run
          unless locked_run.paused?
            raise Error.new("Only paused commit runs can be resumed.", code: "run_not_paused", status: :conflict)
          end

          now = at || Time.current
          event_end = Config.event_end_anchor(locked_event)
          if config.cutoff_passed?(at: now)
            raise Error.new("The roster issuance cutoff has passed.", code: "issuance_cutoff_passed", status: :conflict)
          end

          preview = locked_run.roster_import_preview_id ? RosterImportPreview.lock("FOR SHARE").find_by(id: locked_run.roster_import_preview_id) : nil
          unless preview&.active?(at: now, event_end: event_end)
            raise Error.new("The staged preview for this run has expired or been invalidated.", code: "preview_not_active", status: :conflict)
          end

          if EventWaiver.where(event_id: locked_event.id, active: true, required: true).any? { |w| w.applies_to_ticket_type?(config.ticket_type_id) }
            raise Error.new("An active required waiver applies to the reserved participant roster ticket type.", code: "conflicting_required_waiver")
          end

          # Verify capacity has been restored on the SAME reserved bulk hold before resuming a stock-paused run.
          hold = InventoryAllocation.lock("FOR SHARE").find(locked_run.inventory_allocation_id)
          if locked_run.status == "paused_stock" && hold.remaining_quantity(at: now) <= 0
            raise Error.new(
              "Restore approved capacity on the reserved bulk hold before resuming this stock-paused run.",
              code: "insufficient_hold_capacity",
              status: :conflict
            )
          end

          locked_run.update!(
            status: "queued",
            paused_at: nil,
            pause_reason: nil,
            lease_token: nil,
            lease_expires_at: nil
          )

          AuditLogger.record!(
            action: "roster_issuance.commit_resumed",
            auditable: locked_run,
            actor: locked_actor,
            organization: locked_org,
            event: locked_event,
            metadata: {
              remaining_hold_quantity: hold.remaining_quantity(at: now),
              pending_items: locked_run.items.pending.count
            },
            request: request
          )

          resumed_run = locked_run
        end

        RosterCommitRunJob.perform_later(resumed_run.id) if enqueue && resumed_run
        resumed_run
      end

      private

      def ensure_enabled!
        return if Config.issuance_enabled?

        raise Config::FeatureDisabledError, "Roster ticket issuance is currently disabled for this environment."
      end

      def authorize!(actor:, organization:, event:)
        unless event.organization_id == organization.id
          raise Error.new("Event does not belong to this organization.", code: "tenant_mismatch", status: :not_found)
        end
        return if Authorization.can_issue?(user: actor, organization: organization, event: event)

        raise Error.new(
          "Only the organization owner or an event-authorized manager can control roster commit runs.",
          code: "forbidden",
          status: :forbidden
        )
      end
    end
  end
end

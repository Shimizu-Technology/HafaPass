# frozen_string_literal: true

module RosterImports
  # Allows an authorized organizer to discard an active, unheld preview and
  # immediately clear its staged rows while preserving sibling previews and
  # honoring LegalHold.with_retention_lock.
  class PreviewDiscarder
    class Error < StandardError
      attr_reader :code, :status

      def initialize(message, code: "discard_error", status: :unprocessable_entity)
        super(message)
        @code = code
        @status = status
      end
    end

    def self.call(organization:, event:, preview:, actor:, request: nil, at: nil)
      unless Config.intake_enabled?
        raise Config::FeatureDisabledError, "Roster import intake is currently disabled for this environment."
      end

      LegalHold.with_retention_lock(organization_id: organization.id) do
        locked_org = Organization.lock("FOR NO KEY UPDATE").find(organization.id)
        locked_event = Event.lock("FOR NO KEY UPDATE").find(event.id)
        locked_preview = RosterImportPreview.lock("FOR UPDATE").find_by(id: preview.id)

        unless locked_event.organization_id == locked_org.id &&
            locked_preview&.event_id == locked_event.id &&
            locked_preview.organization_id == locked_org.id
          raise Error.new("Preview not found for this event.", code: "not_found", status: :not_found)
        end

        unless OrganizationAuthorization.allowed?(
          user: actor,
          organization: locked_org,
          permission: :manage_attendees,
          event: locked_event
        )
          raise Error.new("You do not have permission to discard this preview.", code: "forbidden", status: :forbidden)
        end

        now = at || Time.current

        if LegalHoldGuard.preview_held?(organization: locked_org, event: locked_event, preview: locked_preview)
          raise Error.new(
            "This preview is covered by an active legal hold and cannot be discarded.",
            code: "legal_hold",
            status: :conflict
          )
        end

        event_end = Config.event_end_anchor(locked_event)
        if !locked_preview.active?(at: now) || (event_end.present? && event_end <= now)
          raise Error.new(
            "This preview has expired or already been invalidated.",
            code: "preview_not_active",
            status: :conflict
          )
        end

        deleted_rows = locked_preview.rows.delete_all
        locked_preview.update!(
          status: "invalidated",
          staging_purged_at: now,
          invalidated_at: now,
          invalidation_reason: "organizer_discarded",
          revision: locked_preview.revision + 1,
          total_rows: 0,
          ready_count: 0,
          repeated_count: 0,
          excluded_count: 0,
          review_count: 0,
          invalid_count: 0,
          no_email_count: 0
        )

        AuditLogger.record!(
          action: "roster_import.preview_discarded",
          auditable: locked_preview,
          actor: actor,
          organization: locked_org,
          event: locked_event,
          metadata: {
            cleared_row_count: deleted_rows
          },
          request: request
        )

        locked_preview
      end
    end
  end
end

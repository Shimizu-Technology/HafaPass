# frozen_string_literal: true

module RosterImports
  # Allows an authorized organizer to discard a preview and immediately clear its staged rows.
  class PreviewDiscarder
    def self.call(organization:, event:, preview:, actor:, request: nil, at: Time.current)
      ActiveRecord::Base.transaction do
        locked_org = Organization.lock("FOR NO KEY UPDATE").find(organization.id)
        locked_event = Event.lock("FOR NO KEY UPDATE").find(event.id)
        locked_preview = RosterImportPreview.lock("FOR UPDATE").find(preview.id)

        unless locked_event.organization_id == locked_org.id && locked_preview.event_id == locked_event.id
          raise ActiveRecord::RecordNotFound
        end

        deleted_rows = locked_preview.rows.delete_all
        locked_preview.update!(
          status: "invalidated",
          staging_purged_at: at,
          invalidated_at: at,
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

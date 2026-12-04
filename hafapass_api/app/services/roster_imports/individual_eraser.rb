# frozen_string_literal: true

module RosterImports
  # Removes exact verified staged rows by exact authorized row IDs for an
  # individual privacy erasure request (supports both a child at a shared
  # guardian address and a subject without email). Never selects by shared
  # email or name alone, invalidates affected previews, keeps unrelated rows,
  # and makes zero commerce (orders/tickets/deliveries) writes.
  class IndividualEraser
    class Error < StandardError
      attr_reader :code, :status

      def initialize(message, code: "erasure_error", status: :unprocessable_entity)
        super(message)
        @code = code
        @status = status
      end
    end

    Result = Data.define(:erased_row_count, :invalidated_preview_ids)

    def self.call(**)
      new(**).call
    end

    def initialize(event:, row_ids:, actor:, request: nil, at: Time.current)
      @event = event
      @row_ids = Array(row_ids).filter_map { |id| Integer(id.to_s, 10, exception: false) }.uniq
      @actor = actor
      @request = request
      @at = at
    end

    def call
      if row_ids.empty?
        raise Error.new("Exact verified row_ids are required; never erase by shared email or name alone.", code: "row_ids_required")
      end

      # Lock order per design-athlete-import.md §5:
      # LegalHold.with_retention_lock -> Organization (FOR NO KEY UPDATE) -> Event (FOR NO KEY UPDATE)
      # Takes no Order, Ticket, or Delivery locks.
      LegalHold.with_retention_lock(organization_id: event.organization_id) do
        locked_org = Organization.lock("FOR NO KEY UPDATE").find(event.organization_id)
        locked_event = Event.lock("FOR NO KEY UPDATE").find(event.id)

        if LegalHold.active.where(scope_type: "organization", scope_value: locked_org.id.to_s)
            .or(LegalHold.active.where(scope_type: "event", scope_value: locked_event.id.to_s))
            .exists?
          raise Error.new("Event or organization is under an active legal hold.", code: "legal_hold", status: :conflict)
        end

        target_rows = RosterImportRow.where(event_id: locked_event.id, id: row_ids).order(:id).to_a
        if target_rows.size != row_ids.size
          raise Error.new("One or more specified row_ids do not exist for this event.", code: "invalid_row_ids", status: :not_found)
        end

        affected_preview_ids = target_rows.map(&:roster_import_preview_id).uniq.sort
        locked_previews = RosterImportPreview.where(id: affected_preview_ids, event_id: locked_event.id)
          .order(:id)
          .lock("FOR UPDATE")
          .to_a

        erased_count = RosterImportRow.where(event_id: locked_event.id, id: row_ids).delete_all

        locked_previews.each do |preview|
          preview.status = "invalidated"
          preview.invalidated_at = at
          preview.invalidation_reason = "individual_erasure"
          preview.revision += 1
          preview.recompute_counts!
        end

        AuditLogger.record!(
          action: "roster_import.staged_rows_erased",
          auditable: locked_event,
          actor: actor,
          organization: locked_org,
          event: locked_event,
          metadata: {
            erased_row_count: erased_count,
            invalidated_preview_count: locked_previews.size
          },
          request: request
        )

        Result.new(
          erased_row_count: erased_count,
          invalidated_preview_ids: locked_previews.map(&:id)
        )
      end
    end

    private

    attr_reader :event, :row_ids, :actor, :request, :at
  end
end

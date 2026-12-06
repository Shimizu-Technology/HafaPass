# frozen_string_literal: true

module RosterImports
  # Explicitly marks missing/invalid email rows as issue_without_email (or reverts to needs_resolution).
  # Requires the exact literal choice string and never defaults to promotion.
  # Deliberately does NOT support inline email editing; typos must be fixed via a fresh corrected CSV.
  class EmailChoiceUpdater
    class Error < StandardError
      attr_reader :code, :status

      def initialize(message, code: "invalid_request", status: :unprocessable_entity)
        super(message)
        @code = code
        @status = status
      end
    end

    ALLOWED_CHOICES = %w[issue_without_email needs_resolution].freeze

    def self.call(**)
      new(**).call
    end

    def initialize(organization:, event:, preview:, actor:, row_ids:, choice:, request: nil, at: nil)
      @organization = organization
      @event = event
      @preview = preview
      @actor = actor
      @has_invalid_row_id = false
      @row_ids = Array(row_ids).each_with_object([]) do |raw_id, parsed|
        id = parse_row_id(raw_id)
        if id.nil?
          @has_invalid_row_id = true
        else
          parsed << id
        end
      end.uniq
      @choice = choice
      @request = request
      @at = at
    end

    def call
      unless Config.intake_enabled?
        raise Config::FeatureDisabledError, "Roster import intake is currently disabled for this environment."
      end

      unless choice.is_a?(String) && ALLOWED_CHOICES.include?(choice)
        raise Error.new(
          "Provide an explicit choice of 'issue_without_email' or 'needs_resolution'. Upload a fresh CSV to supply an email address.",
          code: "invalid_choice"
        )
      end

      if @has_invalid_row_id
        raise Error.new("One or more selected row IDs are invalid.", code: "invalid_row_ids")
      end

      if row_ids.empty?
        raise Error.new("Select at least one row to update.", code: "row_ids_required")
      end

      ActiveRecord::Base.transaction do
        locked_org = Organization.lock("FOR NO KEY UPDATE").find(organization.id)
        locked_event = Event.lock("FOR NO KEY UPDATE").find(event.id)
        locked_preview = RosterImportPreview.lock("FOR UPDATE").find_by(id: preview.id)

        unless locked_event.organization_id == locked_org.id &&
            locked_preview&.event_id == locked_event.id &&
            locked_preview.organization_id == locked_org.id
          raise Error.new("Preview not found for this event.", code: "not_found", status: :not_found)
        end

        unless OrganizationAuthorization.allowed?(user: actor, organization: locked_org, permission: :manage_attendees, event: locked_event)
          raise Error.new("You do not have permission to update this preview.", code: "forbidden", status: :forbidden)
        end

        now = at || Time.current
        event_end = Config.event_end_anchor(locked_event)
        unless locked_preview.active?(at: now, event_end: event_end)
          raise Error.new("This preview has expired or been invalidated. Upload a fresh CSV.", code: "preview_not_active", status: :conflict)
        end

        rows = locked_preview.rows.where(id: row_ids).order(:id).lock("FOR UPDATE").to_a
        if rows.size != row_ids.size
          raise Error.new("One or more selected rows do not belong to this preview.", code: "invalid_row_ids")
        end

        invalid_target = rows.find { |row| !row.resolvable_for_no_email? }
        if invalid_target
          raise Error.new(
            "Only rows with a missing or invalid email can be toggled for issue-without-email.",
            code: "row_not_resolvable"
          )
        end

        new_outcome = choice == "issue_without_email" ? "ready" : "review"
        rows.each do |row|
          row.update!(outcome: new_outcome, email_choice: choice)
        end

        locked_preview.revision += 1
        locked_preview.recompute_counts!

        AuditLogger.record!(
          action: "roster_import.no_email_resolved",
          auditable: locked_preview,
          actor: actor,
          organization: locked_org,
          event: locked_event,
          metadata: {
            choice: choice,
            updated_count: rows.size,
            revision: locked_preview.revision,
            ready_count: locked_preview.ready_count,
            review_count: locked_preview.review_count,
            without_contact_count: locked_preview.no_email_count
          },
          request: request
        )

        locked_preview
      end
    end

    private

    attr_reader :organization, :event, :preview, :actor, :row_ids, :choice, :request, :at

    def parse_row_id(raw_id)
      return raw_id if raw_id.is_a?(Integer) && raw_id.positive?
      return nil unless raw_id.is_a?(String)

      trimmed = raw_id.strip
      return nil unless /\A\d+\z/.match?(trimmed)

      parsed = Integer(trimmed, 10, exception: false)
      parsed&.positive? ? parsed : nil
    end
  end
end

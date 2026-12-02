# frozen_string_literal: true

module Api
  module V1
    module Organizer
      # End-of-night summary for one event (EventNightSummary). Amounts need
      # view_finance; check-ins need view_attendees (docs/ROLE_MATRIX.md).
      class NightSummariesController < BaseController
        include SpreadsheetExport

        before_action :set_event

        # GET /api/v1/organizer/events/:event_id/night_summary
        def show
          render json: summary.call
        end

        # GET /api/v1/organizer/events/:event_id/night_summary/export
        def export
          rows = summary.csv_rows
          AuditLogger.record!(
            action: "event.night_summary_exported",
            auditable: @event,
            actor: current_user,
            organization: current_organization,
            event: @event,
            metadata: { scope: scope, row_count: rows.size },
            request: request
          )
          stream_csv(
            filename: "#{@event.slug.presence || "event-#{@event.id}"}-night-summary-#{Date.current.iso8601}.csv",
            header: EventNightSummary::CSV_HEADER,
            rows: rows
          )
        end

        private

        def set_event
          response.headers["Cache-Control"] = "private, no-store"
          @event = find_organization_event(params[:event_id])
          return unless @event
          return if amounts? || counts?

          render json: { error: "You do not have permission to perform this action" }, status: :forbidden
        end

        def summary
          @summary ||= EventNightSummary.new(event: @event, amounts: amounts?, counts: counts?)
        end

        def scope
          return "full" if amounts? && counts?

          amounts? ? "amounts" : "counts"
        end

        def amounts?
          return @amounts if defined?(@amounts)

          @amounts = allowed?(:view_finance)
        end

        def counts?
          return @counts if defined?(@counts)

          @counts = allowed?(:view_attendees)
        end

        def allowed?(permission)
          OrganizationAuthorization.allowed?(user: current_user, organization: current_organization,
            permission: permission, event: @event)
        end
      end
    end
  end
end

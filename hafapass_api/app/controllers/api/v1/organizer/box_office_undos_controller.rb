# frozen_string_literal: true

module Api
  module V1
    module Organizer
      # "Undo last sale" for the signed-in box office seller. Only their own
      # most recent cash sale for this event, for a few minutes after it was
      # made; an Owner or Finance login refunds anything else through the refund flow.
      class BoxOfficeUndosController < BaseController
        before_action :set_event

        # GET /api/v1/organizer/events/:event_id/box_office_undo
        def show
          candidate = Commerce::BoxOfficeSaleVoid.candidate(event: @event, user: current_user, order_id: params[:order_id].presence)
          render json: { sale: candidate && sale_json(candidate), checked_at: Time.current, timezone: event_timezone }
        end

        # POST /api/v1/organizer/events/:event_id/box_office_undo
        def create
          result = Commerce::BoxOfficeSaleVoid.call(event: @event, user: current_user, order_id: params.require(:order_id),
            request: request)
          order = result.order.reload
          render json: {
            order_id: order.id,
            reference: order.reference,
            status: order.status,
            refunded_cents: order.refunded_cents,
            replayed: result.replayed,
            returned_cents: result.returned_cents,
            recorded_at: result.recorded_at,
            recorded_by: result.recorded_by,
            timezone: event_timezone
          }, status: result.replayed ? :ok : :created
        rescue ActionController::ParameterMissing
          render json: { error: "order_id is required" }, status: :unprocessable_entity
        rescue Commerce::BoxOfficeSaleVoid::Refused => e
          render json: { error: e.message }, status: :unprocessable_entity
        rescue Commerce::CheckoutLock::Busy
          response.headers["Retry-After"] = Commerce::CheckoutLock::RETRY_AFTER_SECONDS.to_s
          render json: { error: Commerce::CheckoutLock::MESSAGE, code: Commerce::CheckoutLock::CODE }, status: :service_unavailable
        end

        private

        def set_event
          response.headers["Cache-Control"] = "private, no-store"
          @event = find_organization_event(params[:event_id])
          authorize_organization!(:box_office, event: @event) if @event
        end

        def event_timezone
          @event.event_time_zone.tzinfo.name
        end

        def sale_json(candidate)
          order = candidate.fetch(:order)
          tickets = order.tickets.includes(:ticket_type).order(:id).to_a.select { |ticket| ticket.parent_ticket_id.nil? }
          {
            order_id: order.id,
            reference: order.reference,
            status: order.status,
            total_cents: order.total_cents,
            sales_location: order.sales_location.presence || Event::UNSPECIFIED_BOX_OFFICE_LOCATION,
            completed_at: order.completed_at,
            undo_until: candidate.fetch(:undo_until),
            can_undo: candidate.fetch(:unavailable_reason).nil?,
            unavailable_reason: candidate.fetch(:unavailable_reason),
            void: candidate.fetch(:void),
            ticket_count: tickets.count { |ticket| !ticket.cancelled? },
            admitted_count: tickets.count(&:checked_in?),
            lines: tickets.group_by { |ticket| ticket.ticket_type&.name.to_s }.map { |name, group|
              { name: name, quantity: group.size }
            }
          }
        end
      end
    end
  end
end

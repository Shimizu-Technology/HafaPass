# frozen_string_literal: true

class Api::V1::Admin::RosterImportErasuresController < Api::V1::Admin::BaseController
  before_action :set_no_store_headers

  # Exact verified individual staged erasure by exact authorized row_ids.
  # Never selects by shared email or name alone; makes zero commerce writes.
  def create
    event = Event.find(params[:event_id])
    result = RosterImports::IndividualEraser.call(
      event: event,
      row_ids: params[:row_ids],
      actor: current_user,
      request: request
    )

    render json: {
      event_id: event.id,
      erased_row_count: result.erased_row_count,
      invalidated_preview_ids: result.invalidated_preview_ids
    }, status: :ok
  rescue ActiveRecord::RecordNotFound
    render json: { error: "Event not found" }, status: :not_found
  rescue RosterImports::IndividualEraser::Error => e
    render json: { error: e.message, code: e.code }, status: e.status
  end

  private

  def set_no_store_headers
    response.headers["Cache-Control"] = "no-store, private"
    response.headers["Pragma"] = "no-cache"
  end
end

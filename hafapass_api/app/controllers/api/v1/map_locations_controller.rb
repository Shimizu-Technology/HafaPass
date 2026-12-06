# frozen_string_literal: true

class Api::V1::MapLocationsController < ApplicationController
  before_action :require_location_editor!

  def parse
    raw = params[:input].presence || params[:map_location]
    result = MapLocationParser.call(raw)
    if result.success?
      lat = result.latitude.to_f
      lng = result.longitude.to_f
      render json: {
        latitude: lat,
        longitude: lng,
        google_maps_url: VenueDirections.google_maps_check_url(lat, lng)
      }
    else
      render json: { error: result.error }, status: :unprocessable_entity
    end
  end

  private

  def require_location_editor!
    return if current_user&.admin?
    return if current_user&.organization_memberships&.effective&.exists?

    render json: { error: "Organizer or admin access required" }, status: :forbidden
  end
end

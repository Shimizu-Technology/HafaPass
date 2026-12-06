# frozen_string_literal: true

class Api::V1::Admin::VenuesController < Api::V1::Admin::BaseController
  def index
    render json: { venues: Venue.order(:name).map { |venue| serialize(venue) } }
  end

  def create
    attributes = resolved_venue_attributes
    return unless attributes

    persist(Venue.new(attributes), :created)
  end

  def update
    venue = Venue.find(params[:id])
    attributes = resolved_venue_attributes
    return unless attributes

    venue.assign_attributes(attributes)
    persist(venue)
  end

  def destroy
    Venue.find(params[:id]).update!(active: false)
    head :no_content
  end

  private

  def venue_params
    params.permit(:name, :slug, :address, :village, :description, :website_url, :accessibility_notes,
      :verified, :active, :latitude, :longitude, :map_location)
  end

  def resolved_venue_attributes
    attributes = venue_params.to_h
    map_location = attributes.delete("map_location")
    if map_location.present?
      parsed = MapLocationParser.call(map_location)
      unless parsed.success?
        render json: { errors: [parsed.error] }, status: :unprocessable_entity
        return nil
      end
      attributes["latitude"] = parsed.latitude
      attributes["longitude"] = parsed.longitude
    end
    attributes
  end

  def persist(venue, status = :ok)
    if venue.save
      render json: serialize(venue), status: status
    else
      render json: { errors: venue.errors.full_messages }, status: :unprocessable_entity
    end
  rescue ActiveRecord::RecordNotUnique => e
    # Two saves raced for the same link name and the unique index won.
    raise unless PublicSlug.conflict?(e)

    render json: { errors: [Venue.public_slug_taken_message] }, status: :unprocessable_entity
  end

  def serialize(venue)
    venue.as_json.merge(
      latitude: venue.latitude&.to_f,
      longitude: venue.longitude&.to_f,
      upcoming_event_count: venue.events.merge(Event.discoverable).count
    )
  end
end

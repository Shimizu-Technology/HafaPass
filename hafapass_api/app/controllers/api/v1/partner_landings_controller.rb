# frozen_string_literal: true

class Api::V1::PartnerLandingsController < ApplicationController
  skip_before_action :authenticate_user!

  def create
    response.headers["Cache-Control"] = "private, no-store"
    result = PartnerLinks::RecordLanding.call(
      event_id: params[:event_id],
      event_slug: params[:event_slug],
      referral_code: params[:referral_code].presence || params[:ref],
      anonymous_id: params[:anonymous_id]
    )

    render json: {
      valid: true,
      event_id: result.event.id,
      event_slug: result.event.slug,
      referral_code: result.promoter.code,
      event_local_date: result.event_local_date.iso8601,
      recorded: result.recorded
    }, status: result.recorded ? :created : :ok
  rescue PartnerLinks::RecordLanding::EventUnavailable => e
    render json: { valid: false, error: e.message }, status: :not_found
  rescue PartnerLinks::RecordLanding::InvalidPartner, Marketplace::VisitorIdentity::InvalidIdentifier => e
    render json: { valid: false, error: e.message }, status: :unprocessable_entity
  end
end

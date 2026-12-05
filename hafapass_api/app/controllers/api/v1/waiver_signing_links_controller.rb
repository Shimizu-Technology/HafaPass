# frozen_string_literal: true

class Api::V1::WaiverSigningLinksController < ApplicationController
  skip_before_action :authenticate_user!

  def lookup
    response.headers["Cache-Control"] = "private, no-store"
    payload = Waivers::SignViaLink.lookup(token: params[:token])
    render json: payload
  rescue Waivers::SignViaLink::NotFoundError => e
    render json: { error: e.message, code: e.code || "waiver_link_not_found" }, status: :not_found
  end

  def sign
    response.headers["Cache-Control"] = "private, no-store"
    waivers_payload = params[:waivers].presence || (params[:event_waiver_id].present? ? [params] : [])
    expected_required_waiver_ids = if request.request_parameters.key?("required_waiver_ids")
      request.request_parameters["required_waiver_ids"]
    elsif params.key?(:required_waiver_ids)
      params[:required_waiver_ids]
    end
    payload = Waivers::SignViaLink.sign!(
      token: params[:token],
      waivers_payload: waivers_payload,
      expected_required_waiver_ids: expected_required_waiver_ids,
      ip_address: request.remote_ip,
      user_agent: request.user_agent.to_s.first(500)
    )
    render json: payload, status: :ok
  rescue Waivers::SignViaLink::NotFoundError => e
    render json: { error: e.message, code: e.code || "waiver_link_not_found" }, status: :not_found
  rescue Waivers::SignViaLink::SigningError => e
    render json: { error: e.message, code: e.code || "waiver_validation_failed" }, status: :unprocessable_entity
  end
end

# frozen_string_literal: true

class Api::V1::PartnerStatsController < ApplicationController
  skip_before_action :authenticate_user!, raise: false
  skip_before_action :enforce_launch_capability
  before_action :set_security_headers

  rescue_from PartnerStatsLink::MissingSecretError do
    render json: { error: "service_unavailable" }, status: :service_unavailable
  end

  def lookup
    # Credential must arrive in the JSON body only — never in the query string
    # (leaks to Referrer headers and server logs).
    if request.query_parameters.key?("credential")
      render json: { error: "invalid_credential" }, status: :bad_request
      return
    end

    # Require JSON content-type so form-encoded bodies cannot bypass throttling.
    unless request.content_type&.start_with?("application/json")
      render json: { error: "invalid_credential" }, status: :bad_request
      return
    end

    # Reject oversized bodies before parsing (defence against memory/CPU abuse).
    # Check both Content-Length and actual body size (handles chunked transfer).
    if request.content_length.to_i > 16_384 || request.raw_post.bytesize > 16_384
      render json: { error: "invalid_credential" }, status: :content_too_large
      return
    end

    # Read strictly from the parsed request body, never the merged params hash
    # which would silently accept query-string values too.
    credential = request.request_parameters["credential"].to_s.strip
    if credential.blank?
      render json: { error: "invalid_credential" }, status: :unauthorized
      return
    end

    link = PartnerStatsLink.find_by_raw_token(credential)

    unless link&.active?
      render json: { error: "invalid_credential" }, status: :unauthorized
      return
    end

    report_data = PartnerLinks::ReportService.new(event: link.event).report
    partner_data = report_data[:partners]&.find { |p| p[:partner_id] == link.promoter_id }

    unless partner_data
      render json: { error: "invalid_credential" }, status: :unauthorized
      return
    end

    render json: aggregate_response(link, partner_data, report_data)
  end

  private

  def set_security_headers
    response.headers["Cache-Control"] = "private, no-store"
    response.headers["Referrer-Policy"] = "no-referrer"
  end

  def aggregate_response(link, partner_data, report_data)
    {
      partner: {
        name: partner_data[:name],
        code: partner_data[:code],
        category: partner_data[:category]
      },
      event: report_data[:event],
      calculated_at: report_data[:calculated_at],
      commission_base: report_data[:commission_base],
      totals: {
        visits: partner_data[:visits],
        sales: partner_data[:sales],
        gross_charged_cents: partner_data[:gross_charged_cents],
        refunds: partner_data[:refunds],
        refunded_cents: partner_data[:refunded_cents],
        net_charged_cents: partner_data[:net_charged_cents],
        units_sold: partner_data[:units_sold],
        units_returned: partner_data[:units_returned],
        net_units: partner_data[:net_units],
        admission_credentials: partner_data[:admission_credentials],
        admitted: partner_data[:admitted],
        commission: partner_data[:commission]
      },
      visits_by_date: filter_partner(report_data[:visits_by_date], link.promoter_id),
      sales_by_completion_date: filter_partner(report_data[:sales_by_completion_date], link.promoter_id),
      refunds_by_refund_date: filter_partner(report_data[:refunds_by_refund_date], link.promoter_id),
      expires_at: link.expires_at.iso8601
    }
  end

  def filter_partner(dated_rows, promoter_id)
    return [] unless dated_rows

    dated_rows.select { |row| row[:partner_id] == promoter_id }
      .map { |row| row.except(:partner_id) }
  end
end

# frozen_string_literal: true

# Partner sales money is finance data: event-scoped :view_finance opens the
# report and its CSV, with or without a marketing grant.
class Api::V1::Organizer::PartnerSalesReportsController < Api::V1::Organizer::EventResourcesController
  include SpreadsheetExport

  def show
    response.headers["Cache-Control"] = "no-store"
    render json: report.as_json
  end

  def export
    header, rows = report.csv
    AuditLogger.record!(action: "sales.exported", auditable: event, actor: current_user,
      organization: current_organization, metadata: { view: "partner_sales" }, request: request)
    stream_csv(filename: "#{event.slug}-partner-sales.csv", header: header, rows: rows, bom: true)
  end

  private

  def resource_permission
    :view_finance
  end

  def report
    @report ||= PartnerLinks::ReportService.new(event: event)
  end
end

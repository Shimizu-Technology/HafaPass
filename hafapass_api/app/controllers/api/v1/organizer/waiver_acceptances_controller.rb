# frozen_string_literal: true

class Api::V1::Organizer::WaiverAcceptancesController < Api::V1::Organizer::BaseController
  include SpreadsheetExport

  around_action :with_audit_transaction, only: [:resend]
  before_action :set_event

  def export
    return unless authorize_organization!(:manage_events, event: @event)

    csv = Waivers::AcceptancesCsv.new(@event)
    row_count = csv.count
    AuditLogger.record!(
      action: "waiver.acceptances_exported",
      auditable: @event,
      actor: current_user,
      organization: current_organization,
      event: @event,
      metadata: { row_count: row_count, format: "csv" },
      request: request
    )
    stream_csv(
      filename: "hafapass-waivers-#{@event.slug}.csv",
      header: csv.header,
      rows: csv.each_row,
      bom: true
    )
  end

  def pdf
    return unless authorize_organization!(:manage_events, event: @event)

    acceptance = WaiverAcceptance
      .joins(:order, :event_waiver)
      .where("orders.event_id = :event_id OR event_waivers.event_id = :event_id", event_id: @event.id)
      .includes(:event_waiver, :order, ticket: :ticket_type)
      .find_by(id: params[:id])
    return render json: { error: "Signed waiver not found" }, status: :not_found unless acceptance

    pdf_bytes = Waivers::AcceptancePdfGenerator.new(acceptance).generate
    AuditLogger.record!(
      action: "waiver.acceptance_pdf_downloaded",
      auditable: acceptance,
      actor: current_user,
      organization: current_organization,
      event: @event,
      metadata: { waiver_acceptance_id: acceptance.id, ticket_id: acceptance.ticket_id }.compact,
      request: request
    )
    response.headers["Cache-Control"] = "no-store"
    send_data pdf_bytes,
      filename: "hafapass-waiver-#{@event.slug}-#{acceptance.id}.pdf",
      type: "application/pdf",
      disposition: "attachment"
  end

  def resend
    return unless authorize_organization!(:manage_attendees, event: @event)

    ticket = @event.tickets.includes(:order).find_by(id: params[:ticket_id])
    return render json: { error: "Attendee not found" }, status: :not_found unless ticket

    outcome = Waivers::SigningLinks.resend!(
      ticket: ticket,
      actor: current_user,
      recipient_email: params[:recipient_email],
      request: request
    )
    render json: {
      message: "Waiver link queued",
      recipient: outcome[:link].recipient_email
    }, status: :accepted
  rescue Waivers::SigningLinks::CooldownError => e
    render json: { error: e.message }, status: :too_many_requests
  rescue Waivers::SigningLinks::NotEligibleError => e
    render json: { error: e.message }, status: :unprocessable_entity
  end

  private

  def set_event
    @event = find_organization_event(params[:event_id])
  end
end

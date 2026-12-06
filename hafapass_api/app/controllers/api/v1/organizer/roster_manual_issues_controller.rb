# frozen_string_literal: true

class Api::V1::Organizer::RosterManualIssuesController < Api::V1::Organizer::BaseController
  prepend_before_action :set_no_store_headers
  before_action :set_event
  before_action :authorize_roster_issuance!

  def create
    idempotency_key = request.headers["Idempotency-Key"].to_s.strip.presence || params[:idempotency_key].to_s.strip.presence
    if idempotency_key.blank?
      return render json: {
        error: "An Idempotency-Key header is required for manual participant ticket issuance.",
        code: "idempotency_key_required"
      }, status: :unprocessable_entity
    end

    result = RosterImports::ManualIssuer.call(
      organization: current_organization,
      event: @event,
      actor: current_user,
      idempotency_key: idempotency_key,
      channel: params[:channel],
      display_name: params[:display_name],
      email: params[:email],
      issue_without_email: params[:issue_without_email],
      source_scope: params[:source_scope],
      member_id: params[:member_id],
      registration_number: params[:registration_number],
      academy: params[:academy],
      division: params[:division],
      ticket_type_id: params[:ticket_type_id],
      inventory_allocation_id: params[:inventory_allocation_id],
      request: request
    )

    status = (result.replayed || result.outcome == "already_issued") ? :ok : :created
    render json: {
      outcome: result.outcome,
      replayed: result.replayed,
      manual_request_id: result.manual_request.id,
      channel: result.manual_request.channel,
      participant: result.participant ? serialize_participant(result.participant) : nil,
      order: result.order ? {
        id: result.order.id,
        reference: result.order.reference,
        status: result.order.status,
        buyer_email: result.order.public_buyer_email
      } : nil,
      ticket: result.ticket ? {
        id: result.ticket.id,
        status: result.ticket.status,
        attendee_name: result.ticket.attendee_name,
        attendee_email: result.ticket.attendee_email,
        holder_email: result.ticket.holder_email,
        ticket_type_id: result.ticket.ticket_type_id
      } : nil
    }, status: status
  rescue RosterImports::Config::FeatureDisabledError => e
    render json: { error: e.message, code: "roster_issuance_disabled" }, status: :unprocessable_entity
  rescue RosterImports::Config::MissingSecretError => e
    render json: { error: e.message, code: "roster_import_unconfigured" }, status: :service_unavailable
  rescue RosterImports::ManualIssuer::Error => e
    render json: { error: e.message, code: e.code }, status: e.status
  end

  private

  def set_no_store_headers
    response.headers["Cache-Control"] = "no-store, private"
    response.headers["Pragma"] = "no-cache"
  end

  def set_event
    @event = find_organization_event(params[:event_id])
  end

  def authorize_roster_issuance!
    return unless @event
    return if RosterImports::Authorization.can_issue?(user: current_user, organization: current_organization, event: @event)

    render json: {
      error: "Only the organization owner or an event-authorized manager can issue manual roster tickets.",
      code: "forbidden"
    }, status: :forbidden
  end

  def serialize_participant(participant)
    {
      id: participant.id,
      display_name: participant.display_name,
      academy: participant.academy,
      division: participant.division,
      issuance_status: participant.issuance_status,
      email_delivery_intent: participant.email_delivery_intent,
      source_channel: participant.source_channel,
      has_contact_email: participant.contact_email.present?,
      admitted_at: participant.admitted_at
    }
  end
end

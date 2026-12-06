# frozen_string_literal: true

class Api::V1::Organizer::RosterParticipantsController < Api::V1::Organizer::BaseController
  DEFAULT_PER_PAGE = 50
  MAX_PER_PAGE = 200

  prepend_before_action :set_no_store_headers
  before_action :set_event
  before_action :authorize_roster_issuance!

  def index
    page = [params[:page].to_i, 1].max
    per_page = params[:per_page].to_i
    per_page = DEFAULT_PER_PAGE if per_page <= 0
    per_page = [per_page, MAX_PER_PAGE].min

    scope = @event.roster_participants
      .where(organization_id: current_organization.id, retention_anonymized_at: nil)
      .includes(:active_order, :active_ticket)
      .order(:id)

    if RosterParticipant::ISSUANCE_STATUSES.include?(params[:issuance_status].to_s)
      scope = scope.where(issuance_status: params[:issuance_status].to_s)
    end

    query = params[:q].to_s.strip.downcase
    if query.present?
      matched = scope.to_a.select do |participant|
        participant.display_name.to_s.downcase.include?(query) ||
          participant.academy.to_s.downcase.include?(query) ||
          participant.division.to_s.downcase.include?(query)
      end
      total = matched.size
      total_pages = (total.to_f / per_page).ceil
      effective_page = total_pages.positive? ? [page, total_pages].min : 1
      records = matched.slice((effective_page - 1) * per_page, per_page) || []
    else
      total = scope.count
      total_pages = (total.to_f / per_page).ceil
      effective_page = total_pages.positive? ? [page, total_pages].min : 1
      records = scope.offset((effective_page - 1) * per_page).limit(per_page).to_a
    end

    render json: {
      participants: records.map { |p| serialize_participant(p) },
      pagination: {
        page: effective_page,
        per_page: per_page,
        total_count: total,
        total_pages: total_pages
      }
    }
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
      error: "Only the organization owner or an event-authorized manager can access the private participant roster.",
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
      has_member_id: participant.asjjf_member_id.present?,
      has_gi_registration: participant.asjjf_gi_registration_number.present?,
      has_no_gi_registration: participant.asjjf_no_gi_registration_number.present?,
      admitted_at: participant.admitted_at,
      active_order_id: participant.active_order_id,
      active_order_reference: participant.active_order&.reference,
      active_ticket_id: participant.active_ticket_id,
      active_ticket_status: participant.active_ticket&.status,
      created_at: participant.created_at
    }
  end
end

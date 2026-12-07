# frozen_string_literal: true

class Api::V1::Organizer::RosterConfigurationsController < Api::V1::Organizer::BaseController
  prepend_before_action :set_no_store_headers
  before_action :set_event
  before_action :authorize_roster_issuance!

  def show
    config = @event.roster_event_configuration
    render json: {
      issuance_enabled: RosterImports::Config.issuance_enabled?,
      mail_release_enabled: RosterImports::Config.mail_release_enabled?,
      configuration: config ? serialize_configuration(config) : nil
    }
  end

  def update
    config = RosterImports::ConfigurationManager.configure!(
      organization: current_organization,
      event: @event,
      actor: current_user,
      ticket_type_id: params[:ticket_type_id],
      bulk_inventory_allocation_id: params[:bulk_inventory_allocation_id],
      late_inventory_allocation_id: params[:late_inventory_allocation_id],
      issuance_cutoff_at: params[:issuance_cutoff_at],
      request: request
    )
    render json: { configuration: serialize_configuration(config) }
  rescue RosterImports::Config::FeatureDisabledError => e
    render json: { error: e.message, code: "roster_issuance_disabled" }, status: :unprocessable_entity
  rescue RosterImports::ConfigurationManager::Error => e
    render json: { error: e.message, code: e.code }, status: e.status
  end

  def pause
    config = RosterImports::ConfigurationManager.pause!(
      organization: current_organization,
      event: @event,
      actor: current_user,
      reason: params[:reason],
      request: request
    )
    render json: { configuration: serialize_configuration(config) }
  rescue RosterImports::Config::FeatureDisabledError => e
    render json: { error: e.message, code: "roster_issuance_disabled" }, status: :unprocessable_entity
  rescue RosterImports::ConfigurationManager::Error => e
    render json: { error: e.message, code: e.code }, status: e.status
  end

  def resume
    config = RosterImports::ConfigurationManager.resume!(
      organization: current_organization,
      event: @event,
      actor: current_user,
      request: request
    )
    render json: { configuration: serialize_configuration(config) }
  rescue RosterImports::Config::FeatureDisabledError => e
    render json: { error: e.message, code: "roster_issuance_disabled" }, status: :unprocessable_entity
  rescue RosterImports::ConfigurationManager::Error => e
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
      error: "Only the organization owner or an event-authorized manager can manage roster issuance.",
      code: "forbidden"
    }, status: :forbidden
  end

  def serialize_configuration(config)
    bulk = config.bulk_inventory_allocation
    late = config.late_inventory_allocation
    {
      id: config.id,
      event_id: config.event_id,
      ticket_type_id: config.ticket_type_id,
      ticket_type_name: config.ticket_type&.name,
      bulk_inventory_allocation_id: config.bulk_inventory_allocation_id,
      bulk_hold: serialize_hold(bulk),
      late_inventory_allocation_id: config.late_inventory_allocation_id,
      late_hold: serialize_hold(late),
      issuance_cutoff_at: config.issuance_cutoff_at,
      effective_cutoff_at: config.effective_cutoff_at,
      paused: config.paused?,
      paused_at: config.paused_at,
      pause_reason: config.pause_reason,
      updated_at: config.updated_at
    }
  end

  def serialize_hold(hold)
    return nil unless hold

    {
      id: hold.id,
      name: hold.name,
      quantity: hold.quantity,
      issued_quantity: hold.issued_quantity,
      released_quantity: hold.released_quantity,
      remaining_quantity: hold.remaining_quantity
    }
  end
end

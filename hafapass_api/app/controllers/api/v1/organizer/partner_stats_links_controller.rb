# frozen_string_literal: true

class Api::V1::Organizer::PartnerStatsLinksController < Api::V1::Organizer::EventResourcesController
  def show
    response.headers["Cache-Control"] = "no-store"
    link = event.partner_stats_links.active.find_by(promoter_id: params[:promoter_id])
    render json: link ? serialize_link(link) : { link: nil }
  end

  def create
    with_partner_lock(params[:promoter_id]) do |_org, evt, promoter|
      existing = PartnerStatsLink.active.find_by(promoter_id: promoter.id, event_id: evt.id)
      if existing
        render json: { error: "Active link already exists" }, status: :unprocessable_entity
        next
      end

      link = PartnerStatsLink.new(
        promoter: promoter,
        event: evt,
        created_by_user: current_user,
        expires_at: evt.effective_ends_at + 90.days
      )
      if link.save
        AuditLogger.record!(action: "partner_stats_link.created", auditable: link,
          actor: current_user, organization: current_organization, event: evt,
          after_data: { promoter_id: promoter.id, expires_at: link.expires_at.iso8601 }, request: request)
        render json: serialize_link(link), status: :created
      else
        render json: { errors: link.errors.full_messages }, status: :unprocessable_entity
      end
    end
  end

  def reveal
    with_partner_lock(params[:promoter_id]) do |_org, evt, promoter|
      link = PartnerStatsLink.active.find_by!(promoter_id: promoter.id, event_id: evt.id)
      AuditLogger.record!(action: "partner_stats_link.revealed", auditable: link,
        actor: current_user, organization: current_organization, event: evt,
        metadata: { promoter_id: promoter.id }, request: request)
      render json: { fragment_url: link.raw_token }
    end
  end

  def rotate
    with_partner_lock(params[:promoter_id]) do |_org, evt, promoter|
      old_link = PartnerStatsLink.active.lock.find_by(promoter_id: promoter.id, event_id: evt.id)
      old_link&.revoke!(user: current_user)

      new_link = PartnerStatsLink.create!(
        promoter: promoter,
        event: evt,
        created_by_user: current_user,
        expires_at: evt.effective_ends_at + 90.days
      )
      AuditLogger.record!(action: "partner_stats_link.rotated", auditable: new_link,
        actor: current_user, organization: current_organization, event: evt,
        after_data: { promoter_id: promoter.id, old_link_id: old_link&.id }, request: request)
      render json: serialize_link(new_link)
    end
  end

  def revoke
    with_partner_lock(params[:promoter_id]) do |_org, evt, promoter|
      link = PartnerStatsLink.active.lock.find_by!(promoter_id: promoter.id, event_id: evt.id)
      link.revoke!(user: current_user)
      AuditLogger.record!(action: "partner_stats_link.revoked", auditable: link,
        actor: current_user, organization: current_organization, event: evt,
        after_data: { promoter_id: promoter.id }, request: request)
      render json: serialize_link(link)
    end
  end

  private

  def resource_permission
    :view_finance
  end

  def with_partner_lock(promoter_id)
    ActiveRecord::Base.transaction do
      org = Organization.lock("FOR NO KEY UPDATE").find(current_organization.id)
      evt = Event.lock("FOR NO KEY UPDATE").find(event.id)
      raise ActiveRecord::RecordNotFound unless evt.organization_id == org.id

      unless OrganizationAuthorization.allowed?(user: current_user, organization: org,
        permission: :view_finance, event: evt)
        render json: { error: "You do not have permission to perform this action" }, status: :forbidden
        raise ActiveRecord::Rollback
      end

      promoter = evt.promoters.lock.find(promoter_id)
      yield org, evt, promoter
    end
  end

  def serialize_link(link)
    { id: link.id, promoter_id: link.promoter_id, event_id: link.event_id,
      active: link.active?, expires_at: link.expires_at.iso8601,
      revoked_at: link.revoked_at&.iso8601, created_at: link.created_at.iso8601 }
  end
end

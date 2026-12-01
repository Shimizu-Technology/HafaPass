# frozen_string_literal: true

class Api::V1::Organizer::ScannerInviteLinksController < Api::V1::Organizer::BaseController
  around_action :with_audit_transaction, only: [:create, :destroy, :revoke_volunteer]
  before_action :set_event
  before_action :require_scanner_invite_management
  before_action :set_link, only: [:destroy, :revoke_volunteer]

  def index
    links = @event.event_scanner_invite_links
      .includes(:created_by_user, redemptions: [:user, :event_staff_assignment])
      .order(created_at: :desc, id: :desc)

    active_device_counts = @event.scanner_devices.status_active.group(:user_id).count
    include_email = can_manage_staff?

    render json: {
      links: links.map { |link| link_json(link, active_device_counts: active_device_counts, include_email: include_email) },
      default_expires_at: EventScannerInviteLink.default_expires_at_for(@event),
      max_expires_at: EventScannerInviteLink.max_expires_at_for(@event)
    }
  end

  def create
    link, raw_token = ScannerInvites::Manager.create!(
      event: @event,
      actor: current_user,
      label: params[:label],
      max_uses: params[:max_uses],
      expires_at: params[:expires_at],
      request: request
    )
    render json: link_json(link, active_device_counts: {}, include_email: can_manage_staff?).merge(
      token: raw_token,
      join_url: EventScannerInviteLink.join_url_for(raw_token)
    ), status: :created
  rescue ScannerInvites::Manager::ForbiddenError => e
    render json: { error: e.message }, status: :forbidden
  rescue ScannerInvites::Manager::UnprocessableError => e
    render json: { error: e.message }, status: :unprocessable_entity
  end

  def destroy
    link = ScannerInvites::Manager.revoke_link!(link: @link, actor: current_user, request: request)
    active_device_counts = @event.scanner_devices.status_active.group(:user_id).count
    render json: link_json(link, active_device_counts: active_device_counts, include_email: can_manage_staff?)
  rescue ScannerInvites::Manager::ForbiddenError => e
    render json: { error: e.message }, status: :forbidden
  end

  def revoke_volunteer
    outcome = ScannerInvites::Manager.revoke_volunteer!(
      link: @link,
      assignment_id: params[:assignment_id],
      actor: current_user,
      request: request
    )
    active_device_counts = @event.scanner_devices.status_active.group(:user_id).count
    render json: {
      link: link_json(outcome.fetch(:link), active_device_counts: active_device_counts, include_email: can_manage_staff?),
      revoked_assignment_id: outcome.fetch(:assignment).id,
      revoked_devices_count: outcome.fetch(:revoked_devices_count)
    }
  rescue ScannerInvites::Manager::ForbiddenError => e
    render json: { error: e.message }, status: :forbidden
  rescue ScannerInvites::Manager::NotFoundError => e
    render json: { error: e.message }, status: :not_found
  end

  private

  def set_event
    @event = find_organization_event(params[:event_id])
  end

  def require_scanner_invite_management
    authorize_organization!(:manage_scanner_invites, event: @event) if @event
  end

  def set_link
    return unless @event

    @link = @event.event_scanner_invite_links.find_by(id: params[:id])
    render json: { error: "Scanner invite link not found" }, status: :not_found unless @link
  end

  def can_manage_staff?
    OrganizationAuthorization.allowed?(
      user: current_user,
      organization: current_organization,
      permission: :manage_staff,
      event: @event
    )
  end

  def link_json(link, active_device_counts:, include_email:)
    now = Time.current
    volunteers = link.redemptions.sort_by { |r| [-r.joined_at.to_i, -r.id] }.map do |redemption|
      assignment = redemption.event_staff_assignment
      user = redemption.user
      name = [user&.first_name, user&.last_name].compact_blank.join(" ").presence
      entry = {
        redemption_id: redemption.id,
        assignment_id: assignment.id,
        user_id: redemption.user_id,
        name: name || (include_email ? user&.email : "Volunteer ##{redemption.user_id}"),
        assignment_status: assignment.status,
        assignment_effective: assignment.effective?(at: now),
        expires_at: assignment.expires_at,
        joined_at: redemption.joined_at,
        active_devices_count: active_device_counts.fetch(redemption.user_id, 0)
      }
      entry[:email] = user&.email if include_email
      entry
    end

    {
      id: link.id,
      event_id: link.event_id,
      label: link.label,
      status: link.status,
      state: link.state(at: now),
      effective: link.effective?(at: now),
      max_uses: link.max_uses,
      uses_count: link.uses_count,
      expires_at: link.expires_at,
      revoked_at: link.revoked_at,
      created_at: link.created_at,
      created_by: link.created_by_user && {
        id: link.created_by_user_id,
        name: [link.created_by_user.first_name, link.created_by_user.last_name].compact_blank.join(" ").presence
      },
      volunteers: volunteers
    }
  end
end

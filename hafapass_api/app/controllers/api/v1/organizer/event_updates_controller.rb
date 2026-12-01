# frozen_string_literal: true

class Api::V1::Organizer::EventUpdatesController < Api::V1::Organizer::BaseController
  before_action :authorize_manager!
  before_action :set_event

  def index
    rows = @event.event_updates.newest_first.includes(:event, :notice_dispatch)
    rows = rows.where(id: ...params[:before_id].to_i) if params[:before_id].present?
    page = rows.limit(21).to_a
    render json: {
      updates: page.first(20).map { |update| organizer_json(update) },
      next_before_id: page.size > 20 ? page[19].id : nil,
      can_send: EventUpdate.eligible_event?(@event)
    }
  end

  def preview
    return unless available?
    draft = build_draft
    return unless valid_body?(draft)

    count = EventNotices::Recipients.new(@event, broadcast: true).call.size
    return failure(:no_recipients) if count.zero?

    token = verifier.generate(confirmation_payload(draft.body).merge("recipient_count" => count),
      purpose: :event_update, expires_in: 10.minutes)
    render json: { body: draft.body, organizer_name: draft.organizer_name, recipient_count: count, confirmation_token: token }
  end

  def create
    token = params[:confirmation_token].to_s
    return failure(:preview_required, status: :conflict) if token.blank?
    confirmation_key = Digest::SHA256.hexdigest(token)
    previous = @event.event_updates.find_by(confirmation_key: confirmation_key, actor_user: current_user)
    return render json: organizer_json(previous), status: :accepted if previous

    draft = build_draft
    return unless valid_body?(draft)
    payload = verifier.verified(token, purpose: :event_update)
    return failure(:preview_required, status: :conflict) unless payload.is_a?(Hash) && confirmation_payload(draft.body) == payload.except("recipient_count")

    # Permission and rate limit are authoritative under the write locks. The
    # preview count is advisory. Fanout and the final count happen after commit.
    current_organization.with_lock("FOR NO KEY UPDATE") do
      return unless authorize_manager!

      @event.with_lock("FOR NO KEY UPDATE") do
        previous = @event.event_updates.find_by(confirmation_key: confirmation_key, actor_user: current_user)
        return render json: organizer_json(previous), status: :accepted if previous
        return unless available?

        draft.assign_attributes(confirmation_key: confirmation_key, recipient_count: payload.fetch("recipient_count"),
          organizer_name: current_organization.name)
        draft.save!
        AuditLogger.record!(action: "event.update_queued", auditable: draft, actor: current_user, event: @event,
          after_data: { body: draft.body, recipient_count: draft.recipient_count }, request: request)
        draft.create_notice_dispatch!(dispatch_at: Time.current)
      end
    end
    render json: organizer_json(draft), status: :accepted
  end

  private

  def authorize_manager!
    return true if OrganizationAuthorization.manage_event_updates?(user: current_user, organization: current_organization)

    failure(:forbidden, status: :forbidden)
    false
  end

  def set_event
    @event = find_organization_event(params[:event_id])
  end

  def build_draft
    @event.event_updates.build(body: params[:body].is_a?(String) ? params[:body].gsub("\r\n", "\n").strip : "",
      actor_user: current_user, organizer_name: current_organization.name)
  end

  def valid_body?(draft)
    return true if draft.valid?

    failure(:invalid_body, message: draft.errors.full_messages.to_sentence)
    false
  end

  def available?
    if @event.sales_suspended?
      failure(:sales_suspended)
    elsif !EventUpdate.eligible_event?(@event)
      failure(:unavailable)
    elsif @event.event_updates.where(created_at: 24.hours.ago..).limit(EventUpdate::DAILY_LIMIT).count >= EventUpdate::DAILY_LIMIT
      failure(:rate_limit, status: :too_many_requests)
    else
      return true
    end
    false
  end

  def confirmation_payload(body)
    { "event_id" => @event.id, "actor_id" => current_user.id, "body_digest" => Digest::SHA256.hexdigest(body) }
  end

  def verifier
    Rails.application.message_verifier(:event_update_confirmation)
  end

  def organizer_json(update)
    dispatch = update.notice_dispatch
    update.buyer_json.merge(recipient_count: dispatch&.recipient_count || update.recipient_count, dispatched_at: dispatch&.dispatched_at)
  end

  def failure(code, status: :unprocessable_content, message: nil)
    render json: { code: code, error: message || I18n.t(code, scope: %i[event_updates errors]) }, status: status
  end
end

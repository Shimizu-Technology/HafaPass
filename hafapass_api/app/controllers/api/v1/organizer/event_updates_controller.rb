# frozen_string_literal: true

class Api::V1::Organizer::EventUpdatesController < Api::V1::Organizer::BaseController
  before_action :authorize_manager!
  before_action :set_event

  def index
    rows = @event.event_updates.newest_first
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

    recipients = eligible_emails
    return failure(:no_recipients) if recipients.empty?

    token = verifier.generate(confirmation_payload(draft.body, recipients), purpose: :event_update, expires_in: 10.minutes)
    render json: { body: draft.body, organizer_name: draft.organizer_name, recipient_count: recipients.length, confirmation_token: token }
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
    return failure(:preview_required, status: :conflict) unless payload

    recipients = eligible_emails
    return failure(:preview_required, status: :conflict) unless payload == confirmation_payload(draft.body, recipients)

    # Permission and rate limit are authoritative under the write locks. The
    # audience query is done above, and fanout happens after commit.
    current_organization.with_lock("FOR NO KEY UPDATE") do
      return unless authorize_manager!

      @event.with_lock("FOR NO KEY UPDATE") do
        previous = @event.event_updates.find_by(confirmation_key: confirmation_key, actor_user: current_user)
        return render json: organizer_json(previous), status: :accepted if previous
        return unless available?

        draft.assign_attributes(confirmation_key: confirmation_key, recipient_count: recipients.length,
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
    if !EventUpdate.eligible_event?(@event)
      failure(:unavailable)
    elsif @event.event_updates.where(created_at: 24.hours.ago..).limit(EventUpdate::DAILY_LIMIT).count >= EventUpdate::DAILY_LIMIT
      failure(:rate_limit, status: :too_many_requests)
    else
      return true
    end
    false
  end

  def eligible_emails
    EventNotices::Recipients.new(@event).call.keys.sort
  end

  def confirmation_payload(body, emails)
    [@event.id, current_user.id, Digest::SHA256.hexdigest(body), Digest::SHA256.hexdigest(emails.to_json)]
  end

  def verifier
    Rails.application.message_verifier(:event_update_confirmation)
  end

  def organizer_json(update)
    update.buyer_json.merge(recipient_count: update.recipient_count)
  end

  def failure(code, status: :unprocessable_content, message: nil)
    render json: { code: code, error: message || I18n.t(code, scope: %i[event_updates errors]) }, status: status
  end
end

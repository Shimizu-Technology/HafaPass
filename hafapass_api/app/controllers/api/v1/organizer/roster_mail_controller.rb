# frozen_string_literal: true

class Api::V1::Organizer::RosterMailController < Api::V1::Organizer::BaseController
  DEFAULT_PER_PAGE = 50
  MAX_PER_PAGE = 200

  prepend_before_action :set_no_store_headers
  before_action :set_event
  before_action :authorize_roster_mail!

  def show
    now = Time.current
    page = [params[:page].to_i, 1].max
    per_page = params[:per_page].to_i
    per_page = DEFAULT_PER_PAGE if per_page <= 0
    per_page = [per_page, MAX_PER_PAGE].min

    base_scope = RosterParticipantTicket
      .where(organization_id: current_organization.id, event_id: @event.id)
      .includes(:roster_participant, :order, :ticket, :active_message_delivery)

    filtered = base_scope
    if RosterParticipantTicket::CONFIRMATION_STATES.include?(params[:confirmation_state].to_s)
      filtered = filtered.where(confirmation_state: params[:confirmation_state].to_s)
    end
    filtered = filtered.where(status: params[:status].to_s) if RosterParticipantTicket::STATUSES.include?(params[:status].to_s)

    total = filtered.count
    total_pages = (total.to_f / per_page).ceil
    effective_page = total_pages.positive? ? [page, total_pages].min : 1
    records = filtered.order(:id).offset((effective_page - 1) * per_page).limit(per_page).to_a

    event_end = RosterImports::Config.event_end_anchor(@event)
    event_mail_expired = RosterImports::Config.mail_expired?(event: @event, at: now)

    render json: {
      mail_release_enabled: RosterImports::Config.mail_release_enabled?,
      event_mail_expired: event_mail_expired,
      event_end_at: event_end,
      counts: summary_counts(base_scope),
      quota: RosterImports::MailPacer.quota_status(event: @event, now: now),
      participant_tickets: records.map { |pt| serialize_participant_ticket(pt, now: now, event_mail_expired: event_mail_expired) },
      pagination: {
        page: effective_page,
        per_page: per_page,
        total_count: total,
        total_pages: total_pages
      }
    }
  end

  def release
    result = RosterImports::MailReleaser.call(
      organization: current_organization,
      event: @event,
      actor: current_user,
      participant_ticket_ids: params[:participant_ticket_ids],
      order_ids: params[:order_ids],
      release_all_held: params[:release_all_held],
      limit: params[:limit],
      release_reference: params[:release_reference],
      request: request
    )

    render json: {
      release_reference: result.release_reference,
      released_count: result.released_count,
      already_released_count: result.already_released_count,
      skipped_count: result.skipped_count,
      rejected_count: result.rejected_count,
      items: result.items.map do |item|
        {
          participant_ticket_id: item.participant_ticket_id,
          order_id: item.order_id,
          outcome: item.outcome,
          delivery_id: item.delivery_id,
          scheduled_at: item.scheduled_at,
          reason_code: item.reason_code
        }
      end
    }, status: :accepted
  rescue RosterImports::Config::FeatureDisabledError => e
    render json: { error: e.message, code: "roster_mail_release_disabled" }, status: :unprocessable_entity
  rescue RosterImports::MailReleaser::Error => e
    render json: { error: e.message, code: e.code }, status: e.status
  end

  def correct_recipient
    result = RosterImports::RecipientCorrector.call(
      organization: current_organization,
      event: @event,
      actor: current_user,
      participant_ticket_id: params[:participant_ticket_id],
      order_id: params[:order_id],
      new_email: params[:new_email],
      rotate_credentials: params[:rotate_credentials],
      reason: params[:reason],
      correction_reference: params[:correction_reference],
      request: request
    )

    render json: {
      participant_ticket_id: result.participant_ticket_id,
      order_id: result.order_id,
      previous_delivery_id: result.previous_delivery_id,
      replacement_delivery_id: result.replacement_delivery_id,
      credentials_rotated: result.credentials_rotated,
      manifest_generation: result.manifest_generation,
      correction_reference: result.correction_reference,
      scheduled_at: result.scheduled_at
    }, status: :accepted
  rescue RosterImports::Config::FeatureDisabledError => e
    render json: { error: e.message, code: "roster_mail_release_disabled" }, status: :unprocessable_entity
  rescue RosterImports::RecipientCorrector::Error => e
    render json: { error: e.message, code: e.code }, status: e.status
  end

  def reconcile
    result = RosterImports::DeliveryReconciler.reconcile!(
      organization: current_organization,
      event: @event,
      actor: current_user,
      delivery_id: params[:delivery_id],
      outcome: params[:outcome],
      provider_id: params[:provider_id],
      rotate_credentials: params[:rotate_credentials],
      reason: params[:reason],
      correction_reference: params[:correction_reference],
      request: request
    )

    render json: {
      delivery_id: result.delivery_id,
      outcome: result.outcome,
      status: result.status,
      provider_id: result.provider_id,
      credentials_rotated: result.credentials_rotated,
      manifest_generation: result.manifest_generation,
      correction_reference: result.correction_reference
    }
  rescue RosterImports::Config::FeatureDisabledError => e
    render json: { error: e.message, code: "roster_mail_release_disabled" }, status: :unprocessable_entity
  rescue RosterImports::DeliveryReconciler::Error => e
    render json: { error: e.message, code: e.code }, status: e.status
  end

  def replay_unknown
    result = RosterImports::DeliveryReconciler.replay_unknown!(
      organization: current_organization,
      event: @event,
      actor: current_user,
      delivery_id: params[:delivery_id],
      request: request
    )

    render json: {
      delivery_id: result.delivery_id,
      idempotency_key: result.idempotency_key,
      wire_body_digest: result.wire_body_digest,
      scheduled_at: result.scheduled_at
    }, status: :accepted
  rescue RosterImports::Config::FeatureDisabledError => e
    render json: { error: e.message, code: "roster_mail_release_disabled" }, status: :unprocessable_entity
  rescue RosterImports::DeliveryReconciler::Error => e
    render json: { error: e.message, code: e.code }, status: e.status
  end

  def authorize_replacement
    result = RosterImports::DeliveryReconciler.authorize_replacement!(
      organization: current_organization,
      event: @event,
      actor: current_user,
      delivery_id: params[:delivery_id],
      new_email: params[:new_email],
      rotate_credentials: params[:rotate_credentials],
      reason: params[:reason],
      correction_reference: params[:correction_reference],
      request: request
    )

    render json: {
      previous_delivery_id: result.previous_delivery_id,
      replacement_delivery_id: result.replacement_delivery_id,
      recipient: result.recipient,
      credentials_rotated: result.credentials_rotated,
      manifest_generation: result.manifest_generation,
      correction_reference: result.correction_reference,
      scheduled_at: result.scheduled_at
    }, status: :accepted
  rescue RosterImports::Config::FeatureDisabledError => e
    render json: { error: e.message, code: "roster_mail_release_disabled" }, status: :unprocessable_entity
  rescue RosterImports::DeliveryReconciler::Error => e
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

  def authorize_roster_mail!
    return unless @event
    return if RosterImports::Authorization.can_issue?(user: current_user, organization: current_organization, event: @event)

    render json: {
      error: "Only the organization owner or an event-authorized manager can manage roster confirmation mail.",
      code: "forbidden"
    }, status: :forbidden
  end

  def summary_counts(base_scope)
    state_counts = base_scope.group(:confirmation_state).count
    active_held = base_scope.where(status: "active", confirmation_state: "held").count
    active_released = base_scope.where(status: "active", confirmation_state: "released").count
    active_no_email = base_scope.where(status: "active", confirmation_state: "no_email").count
    voided_count = base_scope.where(status: "voided").count
    erased_count = base_scope.where(status: "erased").count

    active_delivery_ids = base_scope.where.not(active_message_delivery_id: nil).select(:active_message_delivery_id)
    deliveries = MessageDelivery.where(id: active_delivery_ids)
    delivery_status_counts = deliveries.group(:status).count
    unknown_count = deliveries.unconfirmed_provider_result.count

    {
      total: base_scope.count,
      held: active_held,
      released: active_released,
      no_email: active_no_email,
      voided: voided_count,
      erased: erased_count,
      by_confirmation_state: state_counts,
      deliveries: {
        queued: delivery_status_counts.fetch("queued", 0),
        sent: delivery_status_counts.fetch("sent", 0),
        delivered: delivery_status_counts.fetch("delivered", 0),
        delayed: delivery_status_counts.fetch("delayed", 0),
        failed: delivery_status_counts.fetch("failed", 0),
        bounced: delivery_status_counts.fetch("bounced", 0),
        complained: delivery_status_counts.fetch("complained", 0),
        suppressed: delivery_status_counts.fetch("suppressed", 0),
        cancelled: delivery_status_counts.fetch("cancelled", 0),
        unknown: unknown_count
      }
    }
  end

  def serialize_participant_ticket(pt, now:, event_mail_expired:)
    delivery = pt.active_message_delivery
    order = pt.order
    participant = pt.roster_participant
    erased = pt.erased? || participant&.erased? || order&.retention_anonymized_at.present? ||
      delivery&.privacy_redacted? == true
    provider_exposed = delivery.present? && (
      delivery.provider_id.present? ||
      delivery.sent? || delivery.delivered? || delivery.delayed? ||
      delivery.bounced? || delivery.complained?
    )
    # Matches the services' ticket_voided rejection: a fully refunded roster
    # order keeps its participant ticket active but can no longer send mail.
    order_closed = order.nil? || order.cancelled? || order.refunded? || order.expired?
    can_release = RosterImports::Config.mail_release_enabled? &&
      !erased && !order_closed &&
      !event_mail_expired &&
      !@event.cancelled? && !@event.archived? &&
      pt.active_status? && pt.confirmation_held? && !pt.no_email?
    can_correct = RosterImports::Config.mail_release_enabled? &&
      !erased && !order_closed &&
      !@event.cancelled? && !@event.archived? &&
      pt.active_status? && !pt.no_email? &&
      order&.user_id.nil? &&
      !(pt.confirmation_released? && event_mail_expired) &&
      !(delivery&.active_send_lease?(now)) &&
      !(delivery&.unconfirmed_provider_result?)

    {
      id: pt.id,
      order_id: pt.order_id,
      order_reference: order&.reference,
      ticket_id: pt.ticket_id,
      ticket_status: pt.ticket&.status,
      display_name: erased ? nil : (participant&.display_name || order&.buyer_name),
      recipient_email: pt.no_email? || erased ? nil : order&.public_buyer_email,
      issuance_kind: pt.issuance_kind,
      email_intent: pt.email_intent,
      confirmation_state: pt.confirmation_state,
      status: pt.status,
      confirmation_released_at: pt.confirmation_released_at,
      # Organizer-supplied references can carry personal data (for example a
      # name), so they are withheld once the participant is erased.
      confirmation_release_reference: erased ? nil : pt.confirmation_release_reference,
      last_corrected_at: pt.last_corrected_at,
      last_correction_reference: erased ? nil : pt.last_correction_reference,
      can_release: can_release,
      can_correct: can_correct,
      requires_credential_rotation_on_correct: provider_exposed,
      active_delivery: delivery ? serialize_delivery(delivery, now: now, redacted: erased) : nil
    }
  end

  def serialize_delivery(delivery, now:, redacted: false)
    redacted ||= delivery.privacy_redacted?
    hide_recipient = redacted || MessageDelivery.placeholder_email?(delivery.recipient)
    {
      id: delivery.id,
      status: delivery.status,
      delivery_lane: delivery.delivery_lane,
      recipient: hide_recipient ? nil : delivery.recipient,
      provider: delivery.provider,
      provider_id: delivery.provider_id,
      attempts: delivery.attempts,
      provider_outcome_unknown: delivery.unconfirmed_provider_result?,
      active_send_lease: delivery.active_send_lease?(now),
      superseded_at: delivery.superseded_at,
      superseded_reason: delivery.superseded_reason,
      supersedes_message_delivery_id: delivery.supersedes_message_delivery_id,
      release_reference: redacted ? nil : delivery.release_reference,
      correction_reference: redacted ? nil : delivery.correction_reference,
      sent_at: delivery.sent_at,
      delivered_at: delivery.delivered_at,
      bounced_at: delivery.bounced_at,
      failed_at: delivery.failed_at,
      suppressed_at: delivery.suppressed_at,
      reconciled_at: delivery.reconciled_at,
      last_error: hide_recipient ? nil : delivery.last_error
    }
  end
end

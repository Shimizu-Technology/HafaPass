# frozen_string_literal: true

class Api::V1::GuestPrivacyRequestsController < ApplicationController
  skip_before_action :authenticate_user!

  def create
    kind = params[:kind].to_s
    order = GuestOrderAccess.find(params[:guest_token])
    unless PrivacyRequest::KINDS.include?(kind) && order && order.id.to_s == params[:order_id].to_s &&
        valid_guest_privacy_email?(order)
      return render json: { error: "A current verified order link is required" }, status: :forbidden
    end

    # Acquire the same FK-equivalent KEY SHARE locks that AuditLog (Rank 1
    # organization) and PrivacyRequest (Rank 3 order) already take inside this
    # transaction, in Rank 1 -> Rank 3 order, before revalidating the current
    # guest credential and buyer address. Commit the request and its submitted
    # audit together BEFORE provider I/O so no ranked DB locks or transactions
    # remain open across synchronous Resend calls.
    #
    # Activate the challenge only after the provider call returns. A send
    # failure or a crash before activation leaves no usable challenge digest.
    # An observed send failure marks the request blocked. The delivery attempt
    # stays non-replayable, and a buyer retry starts a fresh request with a
    # fresh code. Each HTTP phase is bounded by the
    # 10-second timeouts in config/initializers/resend.rb, and the whole
    # provider call by EmailService::GUEST_CHALLENGE_SEND_DEADLINE, so a
    # slowly trickling response still ends in the retryable 503 below.
    organization_id = order.event&.organization_id
    submitted_email = nil
    submitted_guest_access_version = nil
    item = PrivacyRequest.transaction(requires_new: true) do
      Organization.where(id: organization_id).lock("FOR KEY SHARE").load if organization_id
      locked_order = GuestOrderAccess.find(params[:guest_token], lock: "FOR KEY SHARE")
      unless locked_order && locked_order.id == order.id && valid_guest_privacy_email?(locked_order)
        next nil
      end

      buyer_email = locked_order.buyer_email.to_s.strip
      submitted_email = PrivacyRequest.normalize_guest_email(buyer_email)
      submitted_guest_access_version = locked_order.guest_access_version
      created = PrivacyRequest.create!(kind: kind, order: locked_order, requester_email: buyer_email,
        verified_emails: [])
      AuditLogger.record!(action: "privacy_request.submitted", auditable: created,
        metadata: { kind: kind, guest: true }, request: request)
      created
    end
    unless item
      return render json: { error: "A current verified order link is required" }, status: :forbidden
    end

    code = PrivacyRequest.generate_guest_challenge_code
    delivery = begin
      EmailService.send_guest_privacy_challenge_now(item, code)
    rescue StandardError => error
      mark_challenge_delivery_failed!(item, retryable: error.is_a?(Timeout::Error))
      raise
    end

    # Revalidate the current guest credential, subject, and exact normalized
    # destination inside a short ranked Org -> Order -> PrivacyRequest
    # transaction after transport completes.
    activated = PrivacyRequest.transaction(requires_new: true) do
      Organization.where(id: organization_id).lock("FOR KEY SHARE").load if organization_id
      Order.where(id: order.id).lock("FOR KEY SHARE").load
      current_order = GuestOrderAccess.find(params[:guest_token], lock: "FOR KEY SHARE")
      locked_item = PrivacyRequest.lock("FOR UPDATE").find_by(id: item.id, user_id: nil)

      persisted_delivery = if delivery.is_a?(MessageDelivery)
        MessageDelivery.find_by(id: delivery.id)
      else
        MessageDelivery.find_by(privacy_request_id: item.id, template: "guest_privacy_challenge")
      end
      delivery_checked = if delivery.is_a?(MessageDelivery) || persisted_delivery.present?
        persisted_delivery.present? && locked_item.present? &&
          PrivacyRequest.accepted_guest_challenge_delivery?(
            persisted_delivery,
            privacy_request: locked_item,
            destination: submitted_email
          )
      else
        true
      end
      accepted_destination = persisted_delivery ?
        PrivacyRequest.normalize_guest_email(persisted_delivery.recipient) : submitted_email

      eligible = current_order && current_order.id == order.id &&
        current_order.guest_access_version == submitted_guest_access_version &&
        valid_guest_privacy_email?(current_order) &&
        locked_item && locked_item.order_id == current_order.id &&
        locked_item.status == "submitted" && locked_item.verified_at.nil? &&
        locked_item.executed_at.nil? && locked_item.retention_anonymized_at.nil? &&
        valid_guest_privacy_requester_email?(locked_item.requester_email) &&
        delivery_checked &&
        accepted_destination == submitted_email &&
        PrivacyRequest.normalize_guest_email(current_order.buyer_email) == accepted_destination &&
        PrivacyRequest.normalize_guest_email(locked_item.requester_email) == accepted_destination

      unless eligible
        if locked_item && locked_item.status == "submitted" && locked_item.verified_at.nil? &&
            locked_item.executed_at.nil? && locked_item.retention_anonymized_at.nil?
          current_result = locked_item.result.is_a?(Hash) ? locked_item.result : {}
          locked_item.update!(
            status: "blocked",
            guest_challenge_digest: nil,
            guest_challenge_expires_at: nil,
            result: current_result.merge("challenge_activation_blocked" => true)
          )
        end
        next false
      end

      locked_item.issue_guest_challenge!(code: code, guest_access_version: current_order.guest_access_version)
      item = locked_item
      true
    end
    unless activated
      return render json: { error: "A current verified order link is required" }, status: :forbidden
    end

    render json: item.as_json(only: [:id, :kind, :status, :created_at]), status: :created
  rescue Timeout::Error
    response.set_header("Retry-After", "60")
    render json: { error: "We couldn't send your code right now. Try again in a minute.", retryable: true },
      status: :service_unavailable
  end

  def verify
    item = PrivacyRequest.find_by(id: params[:id], user_id: nil)
    return render json: { error: "Invalid or expired challenge" }, status: :forbidden unless
      item&.verify_guest_challenge!(params[:code])

    AuditLogger.record!(action: "privacy_request.verified", auditable: item,
      metadata: { kind: item.kind, proof: "guest_email_challenge" }, request: request)
    render json: { status: item.status }
  end

  private

  def valid_guest_privacy_email?(order)
    order.retention_anonymized_at.nil? && valid_guest_privacy_requester_email?(order.buyer_email)
  end

  def valid_guest_privacy_requester_email?(email)
    PrivacyRequest.valid_guest_email?(email)
  end

  def mark_challenge_delivery_failed!(item, retryable:)
    item.with_lock do
      next unless item.status == "submitted" && item.verified_at.nil? &&
        item.executed_at.nil? && item.retention_anonymized_at.nil?

      current_result = item.result.is_a?(Hash) ? item.result : {}
      item.update!(
        status: "blocked",
        guest_challenge_digest: nil,
        guest_challenge_expires_at: nil,
        result: current_result.merge("challenge_delivery_failed" => true, "retryable" => retryable)
      )
    end
  rescue StandardError => error
    Rails.logger.warn("[GuestPrivacyRequest] Failed to mark challenge delivery failure request=#{item.id}: #{error.class}")
  end
end

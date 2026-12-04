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
    # The challenge digest stays nil until provider delivery succeeds: if the
    # send fails, times out, or the process crashes mid-call, any code that
    # reached the inbox can never verify anything, the request is durably marked
    # blocked, the delivery attempt stays non-replayable, and a retry starts a
    # fresh request with a fresh code. Each HTTP phase is bounded by the
    # 10-second timeouts in config/initializers/resend.rb, and the whole
    # provider call by EmailService::GUEST_CHALLENGE_SEND_DEADLINE, so a
    # slowly trickling response still ends in the retryable 503 below.
    organization_id = order.event&.organization_id
    item = PrivacyRequest.transaction(requires_new: true) do
      Organization.where(id: organization_id).lock("FOR KEY SHARE").load if organization_id
      locked_order = GuestOrderAccess.find(params[:guest_token], lock: "FOR KEY SHARE")
      unless locked_order && locked_order.id == order.id && valid_guest_privacy_email?(locked_order)
        next nil
      end

      buyer_email = locked_order.buyer_email.to_s.strip
      created = PrivacyRequest.create!(kind: kind, order: locked_order, requester_email: buyer_email,
        verified_emails: [buyer_email.downcase])
      AuditLogger.record!(action: "privacy_request.submitted", auditable: created,
        metadata: { kind: kind, guest: true }, request: request)
      created
    end
    unless item
      return render json: { error: "A current verified order link is required" }, status: :forbidden
    end

    code = PrivacyRequest.generate_guest_challenge_code
    begin
      EmailService.send_guest_privacy_challenge_now(item, code)
    rescue StandardError => error
      mark_challenge_delivery_failed!(item, retryable: error.is_a?(Timeout::Error))
      raise
    end

    activated = item.with_lock do
      current_order = GuestOrderAccess.find(params[:guest_token])
      unless item.status == "submitted" && item.verified_at.nil? && item.executed_at.nil? &&
          valid_guest_privacy_requester_email?(item.requester_email) &&
          current_order && current_order.id == item.order_id && valid_guest_privacy_email?(current_order)
        next false
      end

      item.issue_guest_challenge!(code: code)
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
    normalized = email.to_s.strip
    normalized.present? && !normalized.downcase.end_with?("@privacy.invalid")
  end

  def mark_challenge_delivery_failed!(item, retryable:)
    item.with_lock do
      next unless item.status == "submitted" && item.verified_at.nil? && item.executed_at.nil?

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

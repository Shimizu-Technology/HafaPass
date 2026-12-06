# frozen_string_literal: true

class Api::V1::GuestPrivacyRequestsController < ApplicationController
  skip_before_action :authenticate_user!

  def create
    kind = params[:kind].to_s
    return render_ineligible unless PrivacyRequest::KINDS.include?(kind)

    token = params[:guest_token]
    order = GuestOrderAccess.find(token)
    return render_ineligible unless order && order.id.to_s == params[:order_id].to_s

    credential = GuestOrderAccess.challenge_credential(token)
    return render_ineligible unless credential

    item = submit_challenge_request(kind, credential)
    return render_ineligible unless item

    # Keep the code in memory until the email is durably accepted and the
    # credential and delivery can be checked together under lock.
    code = PrivacyRequest.generate_guest_challenge_code
    destination = PrivacyRequest.normalize_guest_email(item.requester_email)
    case send_and_activate(item, code, credential, destination)
    when :accepted
      render json: item.as_json(only: [:id, :kind, :status, :created_at]), status: :created
    when :ineligible
      render_ineligible
    when :timeout
      response.set_header("Retry-After", "60")
      render json: { error: "We couldn't send your code right now. Try again in a minute.", retryable: true },
        status: :service_unavailable
    when :activation_timeout
      response.set_header("Retry-After", "60")
      render json: { error: "We couldn't activate that verification code in time. Please request a new code.", retryable: true },
        status: :service_unavailable
    else
      render json: { error: "We couldn't send your code right now." }, status: :service_unavailable
    end
  end

  def verify
    item = PrivacyRequest.find_by(id: params[:id], user_id: nil)
    return render json: { error: "Invalid or expired challenge" }, status: :forbidden unless
      item&.verify_guest_challenge!(params[:code])

    AuditLogger.record!(action: "privacy_request.verified", auditable: item,
      metadata: { kind: item.kind, proof: "guest_email_challenge" }, request: request)
    render json: { status: item.status }
  rescue PrivacyRequest::GuestChallengeLockTimeout
    response.set_header("Retry-After", "5")
    render json: { error: "We couldn't verify your code right now. Please try again.", retryable: true },
      status: :service_unavailable
  end

  private

  def submit_challenge_request(kind, credential)
    PrivacyRequest.transaction do
      # The audit references the organization. This transaction only inserts
      # a new request, so it can use the ordinary organization -> order order.
      order = PrivacyRequest.lock_guest_order(credential.order_id)
      next unless credential.valid_for?(order) && PrivacyRequest.valid_guest_email?(order.buyer_email)

      item = PrivacyRequest.create!(kind: kind, order: order, requester_email: order.buyer_email.strip,
        verified_emails: [])
      AuditLogger.record!(action: "privacy_request.submitted", auditable: item,
        metadata: { kind: kind, guest: true }, request: request)
      item
    end
  end

  def send_and_activate(item, code, credential, destination)
    request_deadline = PrivacyRequest.guest_challenge_request_deadline
    failure = send_challenge(item, code, credential, request_deadline: request_deadline)
    if failure
      item.with_lock do
        block_challenge!(item, "challenge_delivery_failed" => true, "retryable" => failure == :timeout)
      end
      return failure
    end

    outcome = begin
      item.with_guest_challenge_locks(request_deadline: request_deadline) do |order|
        delivery = item.lock_guest_challenge_delivery
        if EmailService.guest_challenge_recipient_suppressed?(destination, delivery) ||
            !item.guest_challenge_eligible_for?(order, credential: credential, destination: destination)
          block_challenge!(item, "challenge_activation_blocked" => true)
          :ineligible
        elsif !item.accepted_guest_challenge_delivery?(delivery, destination: destination)
          block_challenge!(item, "challenge_activation_blocked" => true)
          :unavailable
        elsif item.issue_guest_challenge!(code: code, credential: credential) == :expired
          block_challenge!(item, "challenge_activation_blocked" => true)
          :ineligible
        else
          :accepted
        end
      end
    rescue PrivacyRequest::GuestChallengeLockTimeout
      item.with_lock do
        block_challenge!(item, "challenge_activation_blocked" => true, "retryable" => true)
      end
      :activation_timeout
    end
    outcome || :ineligible
  end

  def send_challenge(item, code, credential, request_deadline: nil)
    EmailService.send_guest_privacy_challenge_now(item, code, credential: credential, request_deadline: request_deadline)
    nil
  rescue EmailService::GuestChallengeIneligible
    :ineligible
  rescue Timeout::Error, PrivacyRequest::GuestChallengeLockTimeout
    :timeout
  rescue *EmailService::GUEST_CHALLENGE_SEND_FAILURES
    :unavailable
  end

  def block_challenge!(item, markers)
    return unless item.guest_challenge_pending? && item.guest_challenge_digest.blank?

    result = item.result.is_a?(Hash) ? item.result : {}
    item.update!(status: "blocked", result: result.merge(markers))
  end

  def render_ineligible
    render json: { error: "A current verified order link is required" }, status: :forbidden
  end
end

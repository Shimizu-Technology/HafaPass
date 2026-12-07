# frozen_string_literal: true

class Api::V1::Admin::PrivacyRequestsController < Api::V1::Admin::BaseController
  before_action :set_item, except: [:index]

  def index
    response.headers["Cache-Control"] = "private, no-store"
    items = PrivacyRequest.includes(:external_cleanup_targets).order(created_at: :desc).limit(200)
    render json: { requests: items.map { |item| serialize_request(item) } }
  end

  def show
    response.headers["Cache-Control"] = "private, no-store"
    render json: { request: serialized, preview: PrivacyRequestProcessor.new(@item).preview }
  end

  def verify
    if @item.verified?
      return render json: { request: serialized }
    end
    if @item.user.nil?
      return render json: { error: "The guest must pass the emailed challenge" }, status: :unprocessable_entity
    end
    if !ClerkIdentity.verified_email_addresses(@item.user.clerk_id,
        require_available: true).include?(@item.requester_email.downcase)
      return render json: { error: "Clerk does not verify this email for the account" }, status: :unprocessable_entity
    end
    @item.update!(status: "verified", verified_at: Time.current, verified_by: current_user)
    AuditLogger.record!(action: "privacy_request.verified", auditable: @item, actor: current_user,
      metadata: { kind: @item.kind, proof: "clerk_verified_email" }, request: request)
    render json: { request: serialized }
  end

  def execute
    outcome = PrivacyRequestProcessor.new(@item).execute!(actor: current_user, request: request,
      confirm_dry_run: ActiveModel::Type::Boolean.new.cast(params[:confirm_dry_run]) == true)
    render json: outcome.is_a?(Hash) ? { request: serialized, preview: outcome, dry_run: true } : { request: serialized }
  rescue PrivacyRequestProcessor::Blocked => error
    render json: { error: error.message }, status: :conflict
  end

  def retry_external_cleanup
    response.headers["Cache-Control"] = "private, no-store"
    PrivacyRequestProcessor.new(@item).retry_external_cleanup!(actor: current_user, request: request)
    @item.reload
    render json: { request: serialized }
  rescue PrivacyRequestProcessor::Blocked, DataRetention::DestructiveDisabled => error
    render json: { error: error.message }, status: :conflict
  end

  def export
    return render json: { error: "Verify an access request first" }, status: :forbidden unless @item.kind == "access" && @item.verified?

    response.headers["Cache-Control"] = "private, no-store"
    send_data JSON.pretty_generate(PrivacyRequestProcessor.new(@item).export), type: "application/json",
      disposition: "attachment", filename: "hafapass-data-#{@item.id}.json"
  end

  private

  def set_item
    @item = PrivacyRequest.includes(:external_cleanup_targets).find(params[:id])
  end

  def serialized
    serialize_request(@item)
  end

  def serialize_request(item)
    item.as_json(only: [:id, :kind, :status, :requester_email, :user_id, :order_id, :created_at,
      :verified_at, :executed_at, :result]).merge(
        "external_cleanup" => item.external_cleanup_summary
      )
  end
end

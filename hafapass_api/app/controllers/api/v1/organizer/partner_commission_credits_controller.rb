# frozen_string_literal: true

# p1.14. Scoped finance endpoint that authorizes a reversal credit (kind-4
# ledger row) against an over-reversed commission balance, or an approved
# late-win credit linked to a resolved dispute. Marketing-only staff cannot
# reach it; the service re-verifies `:manage_finance` under the sale lock.
class Api::V1::Organizer::PartnerCommissionCreditsController < Api::V1::Organizer::EventResourcesController
  def create
    response.headers["Cache-Control"] = "no-store"
    order = event.orders.find(params.require(:order_id))
    dispute_id = params[:dispute_id]
    dispute = dispute_id.present? ? order.disputes.find(dispute_id) : nil

    result = Commerce::CommissionCreditAuthorization.call(
      order: order,
      actor: current_user,
      reason: params.require(:reason),
      request_key: params.require(:request_key),
      request_payload: request_payload,
      dispute: dispute,
      authorized_cents: params[:authorized_cents]
    )
    render json: result
  rescue Commerce::CommissionCreditAuthorization::Forbidden => e
    render json: { error: e.message }, status: :forbidden
  rescue Commerce::CommissionCreditAuthorization::Conflict => e
    render json: { error: e.message }, status: :conflict
  rescue Commerce::CommissionCreditAuthorization::Invalid => e
    render json: { error: e.message }, status: :unprocessable_entity
  end

  private

  def resource_permission
    :manage_finance
  end

  # Semantic payload (request_key excluded so two keys with the same payload
  # digest consistently, and each new key is capped against the live excess
  # under the sale lock rather than against a prior digest).
  def request_payload
    params.permit(:order_id, :dispute_id, :reason, :authorized_cents).to_h
  end
end

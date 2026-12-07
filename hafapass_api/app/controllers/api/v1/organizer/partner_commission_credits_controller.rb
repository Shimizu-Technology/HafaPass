# frozen_string_literal: true

# p1.14. Scoped finance endpoint that authorizes a reversal credit (kind-4
# ledger row) against an over-reversed commission balance, or an approved
# late-win credit linked to the dispute. Marketing-only staff cannot reach
# it; the service re-verifies `:manage_finance` under the sale lock.
class Api::V1::Organizer::PartnerCommissionCreditsController < Api::V1::Organizer::EventResourcesController
  def create
    order = event.orders.find(params.require(:order_id))
    dispute = params[:dispute_id].present? ? order.disputes.find(params[:dispute_id]) : nil
    response.headers["Cache-Control"] = "no-store"

    payload = request_payload
    result = Commerce::CommissionCreditAuthorization.call(
      order: order, actor: current_user, reason: params.require(:reason),
      request_key: params.require(:request_key), request_payload: payload,
      dispute: dispute, authorized_cents: params[:authorized_cents]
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

  def request_payload
    params.permit(:order_id, :dispute_id, :reason, :request_key, :authorized_cents).to_h.sort.to_h
  end
end

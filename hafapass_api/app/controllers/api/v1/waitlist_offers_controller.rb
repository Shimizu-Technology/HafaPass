# frozen_string_literal: true

class Api::V1::WaitlistOffersController < ApplicationController
  skip_before_action :authenticate_user!

  def show
    response.headers["Cache-Control"] = "private, no-store"
    offer = WaitlistCredential.find_offer(params[:token])
    if !offer && (withdrawn = WaitlistCredential.find_withdrawn_offer(params[:token])) &&
        withdrawn.event.publicly_visible?
      return render json: { code: "offer_withdrawn", event_slug: withdrawn.event.slug }, status: :gone
    end
    return render json: { error: "Waitlist offer not found" }, status: :not_found unless offer&.active? &&
      offer.event.publicly_visible?

    fee = Commerce::ServiceFee.for_event(offer.event, offer.unit_price_cents)
    payload = {
      event_slug: offer.event.slug,
      ticket_type_id: offer.ticket_type_id,
      ticket_type_name: offer.ticket_type.name,
      quantity: offer.quantity,
      unit_price_cents: offer.unit_price_cents,
      all_in_price_cents: fee.all_in_price_cents,
      service_fee_cents: fee.buyer_fee_cents,
      expires_at: offer.expires_at
    }
    if Commerce::PublicPassAvailability.blocked_type_ids(event: offer.event, ticket_types: [offer.ticket_type]).any?
      payload[:sale_unavailable_reason] = Commerce::PublicPassAvailability::CODE
    end
    render json: payload
  end
end

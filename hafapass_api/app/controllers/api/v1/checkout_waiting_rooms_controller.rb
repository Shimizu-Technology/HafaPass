# frozen_string_literal: true

class Api::V1::CheckoutWaitingRoomsController < ApplicationController
  skip_before_action :authenticate_user!

  def show
    render_state(join: false)
  end

  def create
    render_state(join: true)
  end

  private

  def render_state(join:)
    response.headers["Cache-Control"] = "private, no-store"
    visitor_id = request.headers["X-Waiting-Room-Id"].to_s
    unless CheckoutWaitingRooms::Queue::VISITOR_ID.match?(visitor_id)
      return render json: { code: "invalid_waiting_room_id" }, status: :unprocessable_content
    end

    scope = Event.select(:id, :slug, :title, :status, :organizer_profile_id, :live_money_proof_candidate,
      :policy_hold_scope, :checkout_waiting_room_enabled)
    event = Event.find_by_public_slug!(params[:slug], scope: scope)
    return head :not_found unless event.publicly_visible?

    ip_digest = Commerce::CheckoutIpDigest.call(ClientIp.bucket(request.env) || request.remote_ip)
    result = with_available_selection(event) do
      CheckoutWaitingRooms::Queue.new(event: event, visitor_id: visitor_id, ip_digest: ip_digest).status(join: join)
    end
    render json: result
  rescue Commerce::PublicPassAvailability::Unavailable => e
    render json: { code: Commerce::PublicPassAvailability::CODE, error: e.message }, status: :unprocessable_content
  rescue CheckoutWaitingRooms::Queue::NetworkLimit
    response.headers["Retry-After"] = CheckoutWaitingRooms::Queue::PRESENCE_TTL.to_i.to_s
    code = CheckoutWaitingRooms::Queue::NETWORK_LIMIT_CODE
    Rails.logger.warn({ event: code, event_id: event.id, limit: "live_entries" }.to_json)
    render json: { code: code }, status: :too_many_requests
  rescue Commerce::CheckoutLock::Busy
    response.headers["Retry-After"] = Commerce::CheckoutLock::RETRY_AFTER_SECONDS.to_s
    render json: { code: Commerce::CheckoutLock::CODE }, status: :service_unavailable
  end

  def with_available_selection(event)
    ids = Array(params[:ticket_type_ids]).filter_map { |value| Integer(value.to_s, 10, exception: false) }
    return yield if ids.empty?

    # Cartless clients can still enter. Check only types the buyer can see,
    # including types unlocked by a verified code or signed offer.
    pass_ids = visible_passes(event, ids).ids
    return yield if pass_ids.empty?

    line_items = pass_ids.map { |id| { ticket_type_id: id } }
    Passes::Locking.with_lock_retry do
      Event.transaction do
        Commerce::CheckoutLock.with_timeout do
          locked = Passes::Locking.lock_events_for_line_items!(event: event, line_items: line_items)
          unless event.publicly_visible?
            raise ActiveRecord::RecordNotFound
          end
          types = visible_passes(event, pass_ids).preload(:ticket_type_included_events)
          blocked_ids = Commerce::PublicPassAvailability.blocked_type_ids(
            event: event, ticket_types: types, events_by_id: locked.index_by(&:id)
          )
          raise Commerce::PublicPassAvailability::Unavailable, Commerce::PublicPassAvailability::MESSAGE if blocked_ids.any?

          yield
        end
      end
    end
  end

  def visible_passes(event, ids)
    types = event.ticket_types.where(id: ids, is_pass: true)
    unlocked_ids = PromoCode.unlocked_ticket_type_ids(event, request.headers["X-Checkout-Code"])
    offer_token = request.headers["X-Waitlist-Offer-Token"]
    if offer_token.present?
      offer = WaitlistCredential.find_offer(offer_token)
      unlocked_ids += [offer.ticket_type_id] if offer&.event_id == event.id && offer.active?
    end
    types.where(visibility: "public").or(types.where(id: unlocked_ids, visibility: "hidden"))
  end
end

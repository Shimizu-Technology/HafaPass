# frozen_string_literal: true

class Api::V1::CheckoutWaitingRoomsController < ApplicationController
  MAX_CHECKOUT_TICKET_TYPES = 100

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

    check_public_pass_selection!(event)
    ip_digest = Commerce::CheckoutIpDigest.call(ClientIp.bucket(request.env) || request.remote_ip)
    payload = CheckoutWaitingRooms::Queue.new(event: event, visitor_id: visitor_id, ip_digest: ip_digest).status(join: join)
    payload = payload.merge(redirected_from: params[:slug]) if event.slug != params[:slug]
    render json: payload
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

  def check_public_pass_selection!(event)
    ids = Array(params[:ticket_type_ids]).first(MAX_CHECKOUT_TICKET_TYPES).filter_map do |value|
      id = value.to_s
      id.to_i if id.match?(/\A[1-9]\d{0,18}\z/) && id.to_i <= 9_223_372_036_854_775_807
    end
    return if ids.empty?

    # Keep queue polling independent of commerce locks and credentials.
    # The reservation validates the full selection again before any write.
    passes = event.ticket_types.where(id: ids.uniq, is_pass: true, visibility: "public")
      .preload(ticket_type_included_events: :included_event)
    if Commerce::PublicPassAvailability.blocked_type_ids(event: event, ticket_types: passes).any?
      raise Commerce::PublicPassAvailability::Unavailable, Commerce::PublicPassAvailability::MESSAGE
    end
  end
end

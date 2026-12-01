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

    render json: CheckoutWaitingRooms::Queue.new(event: event, visitor_id: visitor_id).status(join: join)
  end
end

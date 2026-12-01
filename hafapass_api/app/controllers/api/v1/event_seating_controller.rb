# frozen_string_literal: true

class Api::V1::EventSeatingController < ApplicationController
  skip_before_action :authenticate_user!
  before_action :optional_authenticate_user!
  # Resolve public visibility before the capability gate can reveal that a hidden event exists.
  prepend_before_action :set_event

  def show
    configuration = @event.event_seating_configuration
    return render json: { error: "Assigned seating is not active" }, status: :not_found unless configuration&.status_active?

    staff = box_office_staff?
    render json: Seating::MapPresenter.call(configuration, staff: staff,
      unlocked_ticket_type_ids: staff ? [] : PromoCode.unlocked_ticket_type_ids(@event, params[:code]))
  end

  def create_hold
    box_office = box_office_staff?

    result = Seating::HoldAllocator.call(
      event: @event,
      event_seat_ids: params[:event_seat_ids],
      accessibility_attested: params[:accessibility_attested],
      user: @current_user,
      public_checkout: !box_office,
      waiting_room_token: params[:waiting_room_token],
      source: box_office ? "box_office" : "online",
      unlocked_ticket_type_ids: box_office ? [] : PromoCode.unlocked_ticket_type_ids(@event, params[:code])
    )
    render json: {
      token: result.token,
      expires_at: result.session.expires_at,
      event_seats: result.session.event_seats.includes(venue_seat: { seating_row: :seating_section }).map { |seat|
        { id: seat.id, display_label: seat.display_label, ticket_type_id: seat.ticket_type_id }
      }
    }, status: :created
  rescue CheckoutWaitingRooms::Admission::Required
    render json: { code: CheckoutWaitingRooms::Admission::CODE,
      error: I18n.t(:admission_required, scope: :checkout_waiting_room, locale: request_locale) }, status: :conflict
  rescue Commerce::CheckoutLock::Busy
    response.headers["Retry-After"] = Commerce::CheckoutLock::RETRY_AFTER_SECONDS.to_s
    render json: { code: Commerce::CheckoutLock::CODE, error: Commerce::CheckoutLock::MESSAGE }, status: :service_unavailable
  rescue Seating::HoldAllocator::HoldError => e
    render json: { error: e.message }, status: :unprocessable_entity
  end

  def destroy_hold
    session = Seating::Credential.find_session(params[:token])
    unless session&.event_seating_configuration&.event_id == @event.id &&
        (session.user_id.nil? || session.user_id == @current_user&.id)
      return render json: { error: "Seat hold not found" }, status: :not_found
    end

    Seating::SessionLifecycle.release!(session, reason: "buyer_released")
    render json: { status: session.reload.status }
  rescue Seating::SessionLifecycle::SessionError => e
    render json: { error: "#{e.message}. Cancel the pending order to release its seats." }, status: :conflict
  end

  private

  # Box office sales sell every ticket type that is switched on, hidden ones included.
  def box_office_staff?
    params[:source] == "box_office" && @current_user.present? &&
      OrganizationAuthorization.allowed?(user: @current_user, organization: @event.organization,
        permission: :box_office, event: @event)
  end

  def set_event
    @event = Event.find_by_public_slug!(params[:slug],
      scope: Event.publicly_visible.published)
  end
end

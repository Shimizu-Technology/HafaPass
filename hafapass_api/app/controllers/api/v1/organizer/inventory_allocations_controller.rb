# frozen_string_literal: true

module Api
  module V1
    module Organizer
      class InventoryAllocationsController < BaseController
        before_action :set_event
        before_action :set_allocation, only: %i[update destroy release issue_comp]

        rescue_from ActiveRecord::RecordNotFound do
          render json: { error: "Hold or ticket type not found." }, status: :not_found
        end
        rescue_from InventoryAllocationManager::Invalid, ActiveRecord::RecordInvalid,
          Commerce::OrderCreator::CheckoutError, EventTimeParser::ParseError do |error|
          render json: { error: error.message }, status: :unprocessable_entity
        end

        rescue_from CheckoutAttempt::Conflict do |error|
          render json: { error: error.message }, status: :conflict
        end

        def index
          render json: { holds: @event.inventory_allocations.order(:id).map(&:report) }
        end

        def create
          type = @event.ticket_types.find(params[:ticket_type_id])
          allocation = type.inventory_allocations.build
          InventoryAllocationManager.new(allocation).save!(attributes)
          render json: allocation.report, status: :created
        end

        def update
          InventoryAllocationManager.new(@allocation).save!(attributes)
          render json: @allocation.report
        end

        def destroy
          InventoryAllocationManager.new(@allocation).destroy!
          head :no_content
        end

        def release
          InventoryAllocationManager.new(@allocation).release!(quantity: params[:quantity])
          render json: @allocation.report
        end

        def issue_comp
          if @allocation.sponsor_package_id
            raise InventoryAllocationManager::Invalid, InventoryAllocation::LINKED_WRITE_ERROR
          end
          if @allocation.roster_reserved? || @allocation.ticket_type.roster_reserved?
            return render json: { error: "Reserved participant roster holds cannot issue generic comps." }, status: :unprocessable_entity
          end
          key = request.headers["Idempotency-Key"].to_s
          if key.blank?
            return render json: { error: "Idempotency-Key is required" }, status: :bad_request
          end
          if key.bytesize > 255
            return render json: { error: "Idempotency-Key is too long" }, status: :unprocessable_entity
          end

          guest_name = params[:guest_name].to_s.strip
          guest_email = params[:guest_email].to_s.strip
          if guest_name.blank? || !URI::MailTo::EMAIL_REGEXP.match?(guest_email)
            return render json: { error: "Enter the attendee's name and a valid email." }, status: :unprocessable_entity
          end

          claim = CheckoutAttempt.claim!(
            key_digest: Digest::SHA256.hexdigest("allocation-comp/#{@allocation.id}/#{current_user.id}/#{key}"),
            request_digest: CheckoutAttempt.fingerprint(name: guest_name, email: guest_email)
          )
          result = Commerce::OrderCreator.call(event: @event,
            line_items: [{ ticket_type_id: @allocation.ticket_type_id, quantity: 1 }],
            buyer_name: guest_name, buyer_email: guest_email, payment_required: false,
            complimentary: true, service_fee: false, source: "guest_list",
            inventory_allocation_id: @allocation.id, checkout_attempt: claim.attempt,
            checkout_lease_token: claim.lease_token, checkout_key_digest: claim.attempt.checkout_key_digest,
            checkout_request_digest: claim.attempt.request_digest)
          render json: { hold: @allocation.reload.report, order_id: result.order.id }, status: :created
        rescue Commerce::OrderCreator::CheckoutError
          claim&.attempt&.reject!(claim.lease_token)
          raise
        end

        private

        def set_event
          @event = find_organization_event(params[:event_id])
          authorize_organization!(:manage_inventory, event: @event) if @event
        end

        def set_allocation
          @allocation = @event.inventory_allocations.find(params[:id])
        end

        def attributes
          parsed = params.permit(:name, :purpose, :quantity, :sales_location, :auto_release_at).to_h
          if parsed.key?("auto_release_at")
            parsed["auto_release_at"] = EventTimeParser.call(parsed["auto_release_at"], timezone: @event.timezone)
          end
          parsed
        end
      end
    end
  end
end

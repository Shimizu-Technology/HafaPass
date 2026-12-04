module Api
  module V1
    module Organizer
      class GuestListEntriesController < BaseController
        include Paginatable

        before_action :set_event
        before_action :set_entry, only: [:update, :destroy, :redeem]

        rescue_from InventoryAllocationManager::Invalid, Commerce::OrderCreator::CheckoutError do |error|
          render json: { error: error.message }, status: :unprocessable_entity
        end
        rescue_from Sponsors::PackageManager::Forbidden do |error|
          render json: { error: error.message }, status: :forbidden
        end
        rescue_from ActiveRecord::RecordInvalid do |error|
          render json: { errors: error.record.errors.full_messages }, status: :unprocessable_entity
        end
        rescue_from ActiveRecord::RecordNotFound do
          render json: { error: "Entry, hold, or ticket type not found" }, status: :not_found
        end

        # GET /api/v1/organizer/events/:event_id/guest_list
        def index
          entries = @event.guest_list_entries
            .includes(:ticket_type, :order, :inventory_allocation)
            .order(created_at: :desc)

          pagy, paginated_entries = paginate(entries)

          render json: {
            guest_list: paginated_entries.map { |e| entry_json(e) },
            meta: pagination_meta(pagy)
          }
        end

        # POST /api/v1/organizer/events/:event_id/guest_list
        def create
          entry = @event.guest_list_entries.build(entry_params)
          entry.added_by = current_user.email

          if params[:inventory_allocation_id].present?
            return unless authorize_organization!(:manage_inventory, event: @event)

            entry.inventory_allocation = @event.inventory_allocations.find(params[:inventory_allocation_id])
          end
          if entry.inventory_allocation
            with_entry_inventory(entry) { create_entry!(entry) }
          else
            GuestListEntry.transaction { create_entry!(entry) }
          end
          render json: entry_json(entry), status: :created
        end

        def update
          if @entry.inventory_allocation && !authorize_organization!(:manage_inventory, event: @event)
            return
          end

          with_entry_inventory(@entry) do
            reject_redeemed!(@entry)
            @entry.assign_attributes(entry_params)
            save_entry!(@entry)
          end
          render json: entry_json(@entry)
        end

        def destroy
          if @entry.inventory_allocation && !authorize_organization!(:manage_inventory, event: @event)
            return
          end

          with_entry_inventory(@entry) do
            reject_redeemed!(@entry)
            @entry.destroy!
          end
          head :no_content
        end

        def redeem
          Commerce::OrderCreator.call(
            event: @event,
            line_items: [{ ticket_type_id: @entry.ticket_type_id, quantity: @entry.quantity }],
            buyer_email: @entry.guest_email.presence || GuestListEntry::PLACEHOLDER_EMAIL,
            buyer_name: @entry.guest_name,
            buyer_phone: @entry.guest_phone,
            payment_required: false,
            service_fee: false,
            complimentary: true,
            source: "guest_list",
            guest_list_entry: @entry,
            guest_list_actor: current_user,
            registration_answers: params[:registration_answers]
          )
          render json: entry_json(@entry.reload)
        end

        private

        def with_entry_inventory(entry)
          InventoryAllocationManager.with_event_lock(@event, [entry.ticket_type_id]) do
            entry.lock! if entry.persisted?
            if (allocation = entry.inventory_allocation)
              allocation.ticket_type.lock!
              allocation.lock!("FOR NO KEY UPDATE")
              if allocation.sponsor_package_id
                raise InventoryAllocationManager::Invalid, InventoryAllocation::LINKED_WRITE_ERROR
              end
            end
            yield
          end
        end

        def reject_redeemed!(entry)
          return unless entry.redeemed?

          raise InventoryAllocationManager::Invalid, "Cannot modify a redeemed entry"
        end

        def create_entry!(entry)
          save_entry!(entry)
          EmailService.send_guest_list_notification_async(entry)
        end

        def save_entry!(entry)
          entry.validate!
          if (allocation = entry.inventory_allocation)
            increase = entry.quantity - (entry.quantity_in_database || 0)
            if increase > allocation.remaining_quantity
              raise InventoryAllocationManager::Invalid, "There are not enough tickets remaining in this hold."
            end
          end
          entry.save!
        end

        def set_event
          return if performed?
          @event = find_organization_event(params[:event_id])
          authorize_organization!(:manage_attendees, event: @event) if @event
        end

        def set_entry
          @entry = @event.guest_list_entries.find(params[:id])
        rescue ActiveRecord::RecordNotFound
          render json: { error: "Entry not found" }, status: :not_found
        end

        def entry_params
          attributes = params.permit(:guest_name, :guest_email, :guest_phone, :notes, :quantity, :ticket_type_id)
          if attributes.key?(:ticket_type_id)
            attributes[:ticket_type_id] = @event.ticket_types.find(attributes[:ticket_type_id]).id
          end
          attributes
        end

        def entry_json(entry)
          {
            id: entry.id,
            guest_name: entry.guest_name,
            guest_email: entry.guest_email,
            guest_phone: entry.guest_phone,
            notes: entry.notes,
            quantity: entry.quantity,
            redeemed: entry.redeemed,
            ticket_type: {
              id: entry.ticket_type.id,
              name: entry.ticket_type.name
            },
            order_id: entry.order_id,
            inventory_allocation_id: entry.inventory_allocation_id,
            sponsor_package_id: entry.inventory_allocation&.sponsor_package_id,
            added_by: entry.added_by,
            created_at: entry.created_at
          }
        end
      end
    end
  end
end

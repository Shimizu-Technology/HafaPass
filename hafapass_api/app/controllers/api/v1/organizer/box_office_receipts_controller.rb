# frozen_string_literal: true

module Api
  module V1
    module Organizer
      class BoxOfficeReceiptsController < BaseController
        before_action :set_event

        # GET /api/v1/organizer/events/:event_id/box_office/orders
        # Recent settled door orders for shift handoff and receipt reopen.
        # Per docs/ROLE_MATRIX.md least privilege, ordinary box-office sellers
        # see other sellers' orders for shift handoff without financial amounts,
        # while managers, owners, and finance see all amounts.
        def index
          limit = params.fetch(:limit, 25).to_i.clamp(1, 50)
          can_view_all_amounts = OrganizationAuthorization.allowed?(
            user: current_user,
            organization: current_organization,
            permission: :view_finance,
            event: @event
          )
          orders = box_office_orders
            .where(status: [:completed, :partially_refunded, :refunded])
            .excluding_test_payments
            .includes(:sold_by, tickets: :ticket_type)
            .order(Arel.sql("COALESCE(orders.completed_at, orders.created_at) DESC, orders.id DESC"))
            .limit(limit)

          render json: {
            orders: orders.map { |order| recent_order_json(order, can_view_all_amounts: can_view_all_amounts) }
          }
        end

        def show
          order = box_office_orders.find(params[:order_id])
          render json: Commerce::BoxOfficeReceipt.new(order).as_json(
            include_amount: can_view_order_amount?(order),
            can_set_email: can_set_walkin_email?(order)
          )
        end

        def email
          address = params[:email]
          unless address.is_a?(String) && valid_address?(address = address.strip.downcase)
            return render json: { error: "Enter a valid email address." }, status: :unprocessable_entity
          end

          result = Order.transaction do
            current_organization.lock!("FOR NO KEY UPDATE")
            @event.lock!("FOR NO KEY UPDATE")
            next unless authorize_organization!(:box_office, event: @event)

            order = box_office_orders.lock.find(params[:order_id])
            receipt = Commerce::BoxOfficeReceipt.new(order)
            unless receipt.fulfilled?
              raise FulfillmentResender::NotAvailable, "Tickets cannot be emailed for this order."
            end

            unless receipt.email
              unless can_set_walkin_email?(order)
                render json: { error: "Only the original seller or an event manager can add an email address to this walk-in order." },
                  status: :forbidden
                next
              end
              add_email!(order, address)
            end
            unless receipt.email.casecmp?(address)
              raise FulfillmentResender::NotAvailable, "Confirm the email address already on this order."
            end

            status = receipt.email_status
            next status if Commerce::BoxOfficeReceipt::ACTIVE_EMAIL_STATUSES.include?(status)

            delivery = FulfillmentResender.call(order: order, requested_by: current_user)
            AuditLogger.record!(action: "order.fulfillment_resent", auditable: order, actor: current_user,
              organization: current_organization, event: @event, metadata: { message_delivery_id: delivery.id },
              request: request)
            delivery.status
          end
          render json: { email: address, email_status: result }, status: :accepted if result
        rescue FulfillmentResender::NotAvailable => e
          render json: { error: e.message }, status: :unprocessable_entity
        rescue FulfillmentResender::Cooldown => e
          render json: { error: e.message }, status: :too_many_requests
        rescue FulfillmentResender::Unconfirmed => e
          render json: { error: e.message }, status: :conflict
        end

        private

        def set_event
          response.headers["Cache-Control"] = "private, no-store"
          @event = find_organization_event(params[:event_id])
          authorize_organization!(:box_office, event: @event) if @event
        end

        def box_office_orders
          @event.orders.where(source: "box_office")
        end

        def can_view_order_amount?(order)
          order.sold_by_id == current_user.id || OrganizationAuthorization.allowed?(
            user: current_user,
            organization: current_organization,
            permission: :view_finance,
            event: @event
          )
        end

        def can_set_walkin_email?(order)
          order.sold_by_id == current_user.id || OrganizationAuthorization.allowed?(
            user: current_user,
            organization: current_organization,
            permission: :manage_staff,
            event: @event
          )
        end

        def recent_order_json(order, can_view_all_amounts: false)
          scannable = order.tickets.reject { |t| t.parent_ticket_id.nil? && t.ticket_type.is_pass? }
          active_scannable = scannable.reject(&:cancelled?)
          admitted_count = active_scannable.count(&:checked_in?)
          payload = {
            id: order.id,
            reference: order.reference,
            buyer_name: order.buyer_name,
            seller_id: order.sold_by_id,
            seller_name: Commerce::BoxOfficeReceipt.seller_display_name(order.sold_by) || "Unassigned",
            sales_location: order.sales_location.presence || Event::UNSPECIFIED_BOX_OFFICE_LOCATION,
            payment_method: order.payment_method,
            status: order.status,
            ticket_count: order.tickets.count { |t| t.parent_ticket_id.nil? && !t.cancelled? },
            admitted_count: admitted_count,
            admitted: active_scannable.any? && admitted_count == active_scannable.size,
            completed_at: order.completed_at || order.created_at
          }
          if can_view_all_amounts || order.sold_by_id == current_user.id
            payload[:total_cents] = order.total_cents
          end
          payload
        end

        def valid_address?(address)
          address.bytesize <= 254 && URI::MailTo::EMAIL_REGEXP.match?(address) &&
            Commerce::BoxOfficeReceipt.deliverable_address?(address)
        end

        def add_email!(order, address)
          if order.user_id.present?
            raise FulfillmentResender::NotAvailable, "This order has already been claimed."
          end

          placeholder = order.buyer_email
          order.update!(buyer_email: address)
          # Match guest purchase recovery without changing customer-supplied
          # attendee addresses or the ownership of an accepted transfer.
          order.tickets.where(holder_user_id: nil, holder_email: placeholder).order(:id).lock.each do |ticket|
            ticket.attendee_email = address if ticket.attendee_email == placeholder
            ticket.update!(holder_email: address)
          end
        end
      end
    end
  end
end

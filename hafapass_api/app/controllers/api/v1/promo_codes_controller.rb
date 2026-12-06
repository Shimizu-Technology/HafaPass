module Api
  module V1
    class PromoCodesController < ApplicationController
      skip_before_action :authenticate_user!

      MAX_LINE_ITEMS = 50

      # POST /api/v1/promo_codes/validate
      # Public endpoint for checkout to preview a promo or access code. Checkout
      # repeats every check under its locks, including caps and per-buyer limits.
      def validate
        event = Event.publicly_visible.published.find_by(id: params[:event_id])
        unless event
          render json: { error: "Event not found" }, status: :not_found
          return
        end

        code_str = PromoCode.normalize(params[:code])
        if code_str.blank?
          render json: { error: "Code is required" }, status: :unprocessable_entity
          return
        end

        if (shape_error = line_items_error)
          render json: { error: shape_error }, status: :unprocessable_entity
          return
        end

        promo = event.promo_codes.includes(:promo_code_ticket_types).find_by(code: code_str)
        unless promo
          render json: { valid: false, error: "Invalid promo code" }, status: :ok
          return
        end

        if (reason = promo.unavailable_reason)
          render json: { valid: false, error: reason }, status: :ok
          return
        end

        lines = requested_lines(event, promo)
        if lines
          ticket_quantity = promo.eligible_ticket_quantity(lines)
          if ticket_quantity.zero?
            render json: { valid: false, error: "This code does not apply to the selected tickets" }, status: :ok
            return
          end
          if promo.max_uses && promo.counts_tickets?
            remaining = [promo.max_uses - promo.reserved_and_finalized_uses, 0].max
            if ticket_quantity > remaining
              error = remaining.zero? ? "This code has reached its usage limit" : "Only #{remaining} #{"ticket".pluralize(remaining)} left with this code"
              render json: { valid: false, error: error }, status: :ok
              return
            end
          end
          discount = promo.line_discounts(lines).sum
        elsif promo.scoped? || promo.per_ticket?
          render json: { valid: false, error: "Refresh the page and try this code again" }, status: :ok
          return
        else
          # Older checkout pages send only the ticket subtotal.
          discount = promo.calculate_discount(params[:subtotal_cents].to_i)
        end
        if promo.promo? && !discount.positive?
          render json: { valid: false, error: "This code does not apply to the selected tickets" }, status: :ok
          return
        end

        # Checkout sends its pre-discount all-in total; the fee stays on the
        # undiscounted price, so this is the exact amount the card would pay.
        if params[:total_cents].present? && card_payment_required?
          remaining = params[:total_cents].to_i - discount
          if remaining.between?(1, Commerce::OrderCreator::MINIMUM_CHARGE_CENTS - 1)
            render json: { valid: false, error: Commerce::OrderCreator::MINIMUM_CHARGE_MESSAGE }, status: :ok
            return
          end
        end

        render json: {
          valid: true,
          promo_code_id: promo.id,
          code: promo.code,
          kind: promo.kind,
          discount_type: promo.discount_type,
          discount_value: promo.discount_value,
          discount_scope: promo.discount_scope,
          discount_cents: discount,
          ticket_type_ids: promo.scoped? ? visible_scoped_ids(event, promo) : nil,
          description: promo.description
        }
      end

      private

      # line_items, when sent, must be a list of objects whose ticket_type_id
      # and quantity are whole numbers (or digit strings).
      def line_items_error
        items = params[:line_items]
        return nil if items.nil?
        return "line_items must be a list" unless items.is_a?(Array)

        well_formed = items.first(MAX_LINE_ITEMS).all? do |item|
          item.is_a?(ActionController::Parameters) && whole_number?(item[:ticket_type_id]) && whole_number?(item[:quantity])
        end
        well_formed ? nil : "Each line item needs a numeric ticket_type_id and quantity"
      end

      def whole_number?(value)
        value.is_a?(Integer) || (value.is_a?(String) && value.match?(/\A-?\d+\z/))
      end

      # The code's ticket types this buyer may see: public ones and hidden
      # ones the code unlocks, never switched-off ones (as on the event page).
      def visible_scoped_ids(event, promo)
        event.ticket_types.legacy_checkout.where(id: promo.scoped_ticket_type_ids).order(:id).pluck(:id, :visibility)
          .filter_map { |id, visibility| id if visibility == "public" || (visibility == "hidden" && promo.unlocks?(id)) }
      end

      # The selected tickets at their current prices, or nil when the request
      # names none. A hidden type counts only when this code unlocks it.
      def requested_lines(event, promo)
        items = params[:line_items]
        return nil unless items.is_a?(Array) && items.any?

        quantities = items.first(MAX_LINE_ITEMS).each_with_object(Hash.new(0)) do |item, sums|
          id = item[:ticket_type_id].to_i
          quantity = item[:quantity].to_i
          sums[id] += quantity if id.positive? && quantity.positive?
        end
        types = event.ticket_types.legacy_checkout.where(id: quantities.keys).includes(:pricing_tiers).index_by(&:id)
        quantities.sort.filter_map do |id, quantity|
          type = types[id]
          next unless type && (type.publicly_listed? || (type.hidden? && promo.unlocks?(id)))

          { ticket_type_id: id, unit_price_cents: type.current_price_cents, quantity: quantity }
        end
      end

      def card_payment_required?
        StripeService.payment_enabled?
      rescue StripeService::PaymentError
        false
      end
    end
  end
end

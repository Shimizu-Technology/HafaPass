# frozen_string_literal: true

module Api
  module V1
    module Organizer
      # Data for the printable walk-up "Buy here" sign: the event's public link,
      # the prices a buyer pays online, and (for people who manage codes) the
      # access codes that can go on the sign as a ?code= link.
      class DoorKitsController < BaseController
        before_action :set_event

        # GET /api/v1/organizer/events/:event_id/door_kit
        def show
          ticket_types = @event.ticket_types.includes(:pricing_tiers).order(:sort_order, :id).to_a
          codes = can_manage_codes? ? sign_codes(ticket_types) : []
          render json: {
            event: {
              id: @event.id,
              title: @event.title,
              slug: @event.slug,
              status: @event.status,
              starts_at: @event.starts_at,
              ends_at: @event.ends_at,
              doors_open_at: @event.doors_open_at,
              timezone: @event.event_time_zone.tzinfo.name,
              venue_name: @event.venue_name,
              venue_city: @event.venue_city
            },
            public_url: PublicSiteUrl.event(@event),
            # The storefront's own gate: when sales are paused or closed the
            # sign must not tell people to buy.
            sales_status: @event.sales_status,
            ticket_types: ticket_types.select { |type| type.publicly_listed? && type.on_sale? }.map { |type| type_json(type) },
            access_codes: codes,
            can_manage_codes: can_manage_codes?
          }
        end

        private

        def set_event
          response.headers["Cache-Control"] = "private, no-store"
          @event = find_organization_event(params[:event_id])
          return unless @event
          return if allowed?(:manage_events) || allowed?(:box_office)

          render json: { error: "You do not have permission to perform this action" }, status: :forbidden
        end

        def can_manage_codes?
          return @can_manage_codes if defined?(@can_manage_codes)

          @can_manage_codes = allowed?(:manage_marketing)
        end

        def allowed?(permission)
          OrganizationAuthorization.allowed?(user: current_user, organization: current_organization,
            permission: permission, event: @event)
        end

        # Access codes a crowd can share from one sign: usable now, not part
        # of a bulk batch of single-use codes, and unlocking a type that is
        # on sale with tickets left (the storefront's checks).
        def sign_codes(ticket_types)
          by_id = ticket_types.index_by(&:id)
          @event.promo_codes.includes(:promo_code_ticket_types).where(kind: "access", batch_id: nil).order(:code).filter_map do |code|
            next unless code.usable?

            unlocked = code.scoped_ticket_type_ids.filter_map { |id| by_id[id] }
              .select { |type| type.on_sale? && available_quantity(type).positive? }
            next if unlocked.empty?

            {
              code: code.code,
              discounts: code.discounts?,
              # Sign prices are before this discount; the sign says so.
              discount_label: code.description,
              remaining_uses: code.max_uses && [code.max_uses - code.current_uses, 0].max,
              expires_at: code.expires_at,
              ticket_types: unlocked.map { |type| type_json(type) }
            }
          end
        end

        # One availability calculation per ticket type per request.
        def available_quantity(type)
          (@available_quantities ||= {})[type.id] ||= type.available_quantity
        end

        def type_json(type)
          price = type.current_price_cents
          {
            id: type.id,
            name: type.name,
            visibility: type.visibility,
            is_pass: type.is_pass?,
            price_cents: price,
            all_in_price_cents: Commerce::ServiceFee.for_event(@event, price).all_in_price_cents,
            sold_out: available_quantity(type).zero?
          }
        end
      end
    end
  end
end

module Api
  module V1
    module Organizer
      class PromoCodesController < BaseController
        include SpreadsheetExport

        BULK_MAX_COUNT = 500
        BULK_LENGTHS = (6..16)
        # No 0/O or 1/I/L, so a code read aloud or from paper is typed right.
        BULK_ALPHABET = "ABCDEFGHJKMNPQRSTUVWXYZ23456789".chars.freeze
        CSV_HEADER = ["Code", "Kind", "Discount", "Ticket types", "Uses", "Max uses", "Counts", "Per buyer", "Active",
          "Starts", "Expires", "Orders", "Tickets", "Discount total", "Gross", "Net", "Refunded", "Link", "Batch"].freeze
        # Sales totals follow docs/ROLE_MATRIX.md: only members with
        # view_finance see them. Marketing-only members keep the counts.
        MONEY_REPORT_KEYS = %i[discount_cents gross_cents net_cents refunded_cents].freeze
        MONEY_CSV_COLUMNS = ["Discount total", "Gross", "Net", "Refunded"].freeze

        before_action :set_event
        before_action :set_promo_code, only: [:show, :update, :destroy]

        # GET /api/v1/organizer/events/:event_id/promo_codes
        def index
          promo_codes = @event.promo_codes.includes(promo_code_ticket_types: :ticket_type).order(created_at: :desc).to_a
          report = PromoCodeReport.for(promo_codes)
          render json: promo_codes.map { |pc| promo_code_json(pc, report) }
        end

        # GET /api/v1/organizer/events/:event_id/promo_codes/:id
        def show
          render json: promo_code_json(@promo_code, PromoCodeReport.for([@promo_code]))
        end

        # POST /api/v1/organizer/events/:event_id/promo_codes
        def create
          promo_code = @event.promo_codes.build(parsed_promo_code_params)
          assign_ticket_types(promo_code) if params.key?(:ticket_type_ids)
          if promo_code.save
            render json: promo_code_json(promo_code, {}), status: :created
          else
            render json: { errors: promo_code.errors.full_messages }, status: :unprocessable_entity
          end
        end

        # PATCH /api/v1/organizer/events/:event_id/promo_codes/:id
        #
        # docs/LOCKING.md: event → code row → its ticket type links, the order
        # checkout reads them in, so a checkout never sees half an edit.
        def update
          saved = PromoCode.transaction do
            @event.lock!("FOR NO KEY UPDATE")
            @promo_code.lock!
            @promo_code.assign_attributes(parsed_promo_code_params)
            before_ids = @promo_code.scoped_ticket_type_ids
            assign_ticket_types(@promo_code) if params.key?(:ticket_type_ids)
            next false unless @promo_code.save

            after_ids = @promo_code.reload.scoped_ticket_type_ids
            if after_ids != before_ids
              @promo_code.record_ticket_type_change!(after_ids)
            end
            true
          end
          if saved
            render json: promo_code_json(@promo_code, PromoCodeReport.for([@promo_code]))
          else
            render json: { errors: @promo_code.errors.full_messages }, status: :unprocessable_entity
          end
        end

        # DELETE /api/v1/organizer/events/:event_id/promo_codes/:id
        def destroy
          destroyed = PromoCode.transaction do
            @event.lock!("FOR NO KEY UPDATE")
            @promo_code.lock!
            @promo_code.destroy
          end
          if destroyed
            head :no_content
          else
            render json: { error: "Codes with redemption history cannot be deleted" }, status: :unprocessable_entity
          end
        end

        # POST /api/v1/organizer/events/:event_id/promo_codes/bulk
        # Creates `count` unique single-use codes (one order each) sharing the
        # submitted settings. They are new rows no checkout can see until this
        # commits, so no event lock is needed.
        def bulk
          count = Integer(params[:count].to_s, exception: false)
          length = Integer((params[:length].presence || 8).to_s, exception: false)
          prefix = PromoCode.normalize(params[:prefix].to_s).to_s
          unless count&.between?(1, BULK_MAX_COUNT)
            return render json: { errors: ["Choose between 1 and #{BULK_MAX_COUNT} codes"] }, status: :unprocessable_entity
          end
          unless length && BULK_LENGTHS.cover?(length)
            return render json: { errors: ["Random part must be #{BULK_LENGTHS.min}–#{BULK_LENGTHS.max} characters"] }, status: :unprocessable_entity
          end
          if prefix.present? && (!prefix.match?(PromoCode::CODE_FORMAT) || prefix.length + length > PromoCode::MAX_CODE_LENGTH)
            return render json: { errors: ["Prefix can use letters, numbers, dashes and underscores, up to #{PromoCode::MAX_CODE_LENGTH - length} characters"] },
              status: :unprocessable_entity
          end

          batch_id = SecureRandom.uuid
          template = @event.promo_codes.build(parsed_promo_code_params.merge(code: "#{prefix}#{'A' * length}", max_uses: 1,
            usage_unit: "orders", batch_id: batch_id))
          assign_ticket_types(template) if params.key?(:ticket_type_ids)
          # The template's code is a placeholder (each generated code is
          # checked below), so only the other settings' errors count.
          setting_errors = template.valid? ? [] : template.errors.reject { |error| error.attribute == :code }.map(&:full_message)
          return render json: { errors: setting_errors }, status: :unprocessable_entity if setting_errors.any?

          codes = unique_codes(prefix, length, count)
          now = Time.current
          attributes = template.attributes.except("id", "code", "created_at", "updated_at", "current_uses")
          PromoCode.transaction do
            ids = PromoCode.insert_all!(codes.map { |code| attributes.merge("code" => code, "created_at" => now, "updated_at" => now) },
              returning: :id).rows.flatten
            links = ids.product(template.promo_code_ticket_types.map(&:ticket_type_id))
            if links.any?
              PromoCodeTicketType.insert_all!(links.map { |code_id, type_id|
                { promo_code_id: code_id, ticket_type_id: type_id, created_at: now, updated_at: now }
              })
            end
            PromoCode.find(ids.first).record_bulk_generation!(ids.length)
            # insert_all runs no callbacks; the event may now accept codes.
            PublicEventCache.bump_after_commit!
          end
          render json: { batch_id: batch_id, count: codes.length, codes: codes }, status: :created
        end

        # GET /api/v1/organizer/events/:event_id/promo_codes/export(.csv)?batch_id=
        # Every code with its share link and results, or one generated batch.
        def export
          scope = @event.promo_codes.includes(promo_code_ticket_types: :ticket_type).order(:created_at, :id)
          scope = scope.where(batch_id: params[:batch_id].to_s) if params[:batch_id].present?
          promo_codes = scope.to_a
          report = PromoCodeReport.for(promo_codes)
          rows = promo_codes.map { |pc| csv_row(pc, report.fetch(pc.id, PromoCodeReport::EMPTY)) }
          header = CSV_HEADER
          unless can_view_finance?
            money_indexes = MONEY_CSV_COLUMNS.map { |column| CSV_HEADER.index(column) }
            header = CSV_HEADER - MONEY_CSV_COLUMNS
            rows = rows.map { |row| row.reject.with_index { |_, index| money_indexes.include?(index) } }
          end
          stream_csv(filename: "#{@event.slug}-codes#{params[:batch_id].present? ? '-batch' : ''}.csv", header: header, rows: rows)
        end

        private

        def set_event
          return if performed?
          @event = find_organization_event(params[:event_id])
          authorize_organization!(:manage_marketing, event: @event) if @event
        end

        def set_promo_code
          @promo_code = @event.promo_codes.find(params[:id])
        rescue ActiveRecord::RecordNotFound
          render json: { error: "Promo code not found" }, status: :not_found
        end

        def promo_code_params
          params.permit(:code, :kind, :discount_type, :discount_value, :discount_scope, :max_uses, :usage_unit, :max_per_buyer,
            :starts_at, :expires_at, :active)
        end

        def parsed_promo_code_params
          attributes = promo_code_params.to_h
          attributes["discount_value"] = 0 if attributes["kind"] == "access" && attributes.key?("discount_value") && attributes["discount_value"].blank?
          %w[starts_at expires_at].each do |key|
            attributes[key] = EventTimeParser.call(attributes[key], timezone: @event.timezone) if attributes.key?(key)
          end
          attributes
        rescue EventTimeParser::ParseError => e
          raise ActionController::BadRequest, e.message
        end

        # Replaces the code's ticket types with the submitted IDs, which must
        # all be this event's ticket types. A blank list clears them.
        def assign_ticket_types(promo_code)
          raw = Array(params[:ticket_type_ids]).reject { |id| id.to_s.strip.empty? }
          ids = raw.map { |id| Integer(id.to_s, 10, exception: false) }
          raise ActionController::BadRequest, "Ticket types must be listed by ID" if ids.any? { |id| id.nil? || !id.positive? }

          ids.uniq!
          types = @event.ticket_types.where(id: ids).to_a
          raise ActionController::BadRequest, "Choose ticket types from this event" if types.length != ids.length

          existing = promo_code.promo_code_ticket_types.to_a
          existing.each { |link| link.mark_for_destruction unless ids.include?(link.ticket_type_id) }
          (ids - existing.map(&:ticket_type_id)).each do |id|
            promo_code.promo_code_ticket_types.build(ticket_type: types.find { |type| type.id == id })
          end
          promo_code.instance_variable_set(:@scoped_ticket_type_ids, nil)
        end

        def unique_codes(prefix, length, count)
          codes = Set.new
          while codes.size < count
            needed = count - codes.size
            candidates = Array.new(needed * 2) { prefix + Array.new(length) { BULK_ALPHABET.sample(random: SecureRandom) }.join }.uniq
            candidates -= codes.to_a
            taken = @event.promo_codes.where(code: candidates).pluck(:code)
            (candidates - taken).first(needed).each { |code| codes << code }
          end
          codes.to_a
        end

        def can_view_finance?
          return @can_view_finance if defined?(@can_view_finance)

          @can_view_finance = OrganizationAuthorization.allowed?(user: current_user, organization: current_organization,
            permission: :view_finance, event: @event)
        end

        def share_url(pc)
          "#{PublicSiteUrl.event(@event)}?code=#{CGI.escape(pc.code)}"
        end

        def promo_code_json(pc, report)
          results = report.fetch(pc.id, PromoCodeReport::EMPTY)
          results = results.except(*MONEY_REPORT_KEYS) unless can_view_finance?
          links = pc.promo_code_ticket_types.reject(&:marked_for_destruction?)
          {
            id: pc.id,
            code: pc.code,
            kind: pc.kind,
            discount_type: pc.discount_type,
            discount_value: pc.discount_value,
            discount_scope: pc.discount_scope,
            description: pc.description,
            max_uses: pc.max_uses,
            usage_unit: pc.usage_unit,
            max_per_buyer: pc.max_per_buyer,
            current_uses: pc.current_uses,
            starts_at: pc.starts_at,
            expires_at: pc.expires_at,
            active: pc.active,
            usable: pc.usable?,
            batch_id: pc.batch_id,
            ticket_type_ids: links.map(&:ticket_type_id).sort,
            ticket_type_names: links.sort_by(&:ticket_type_id).map { |link| link.ticket_type.name },
            share_url: share_url(pc),
            report: results,
            created_at: pc.created_at
          }
        end

        def csv_row(pc, results)
          discount = if pc.discounts?
            amount = pc.percentage? ? "#{pc.discount_value}%" : UsdMoney.format_cents(pc.discount_value)
            pc.per_ticket? ? "#{amount} per ticket" : "#{amount} per order"
          else
            "None"
          end
          [
            pc.code, pc.kind, discount, pc.promo_code_ticket_types.map { |link| link.ticket_type.name }.sort.join("; ").presence || "All",
            pc.current_uses, pc.max_uses || "Unlimited", pc.usage_unit, pc.max_per_buyer || "Unlimited", pc.active ? "Yes" : "No",
            pc.starts_at&.in_time_zone(@event.timezone)&.iso8601, pc.expires_at&.in_time_zone(@event.timezone)&.iso8601,
            results[:uses], results[:tickets], money(results[:discount_cents]), money(results[:gross_cents]), money(results[:net_cents]),
            money(results[:refunded_cents]), share_url(pc), pc.batch_id
          ]
        end

        def money(cents)
          SpreadsheetExport::Amount.new(format("%.2f", cents.to_i / 100.0))
        end
      end
    end
  end
end

# frozen_string_literal: true

require "digest"

module Api
  module V1
    module Organizer
      class BoxOfficeController < BaseController
        include SpreadsheetExport

        OFFLINE_JOURNAL_ACTIONS = %i[sync_offline_cash close_offline_pack handoff_offline_pack offline_pack_status].freeze

        # The original signed-in seller can settle a previously issued pack
        # after losing event access. These endpoints only resolve that signed grant.
        skip_before_action :require_current_organization, only: OFFLINE_JOURNAL_ACTIONS
        before_action :set_event, except: OFFLINE_JOURNAL_ACTIONS
        before_action :set_offline_pack, only: OFFLINE_JOURNAL_ACTIONS

        rescue_from Commerce::OfflineCash::Invalid, with: :render_offline_error

        def issue_offline_pack
          response.headers["Cache-Control"] = "private, no-store"
          attributes = params.permit(:device_id, :sales_location, line_items: [:ticket_type_id, :quantity])
          pack = Commerce::OfflineCash::PackManager.issue!(event: @event, seller: current_user,
            device_id: attributes[:device_id], location: attributes[:sales_location], line_items: attributes[:line_items])
          render json: pack.reload.as_door_pack
        rescue Commerce::CheckoutLock::Busy => e
          render_offline_busy(e)
        end

        def sync_offline_cash
          attributes = params.permit(:device_id, :occurred_at, :tendered_cents, :change_cents, :recover_online,
            line_items: [:ticket_type_id, :quantity])
          result = Commerce::OfflineCash::SyncSale.call(pack: @offline_pack, key: request.headers["Idempotency-Key"],
            parameters: attributes, request: request)
          render json: { id: result.order.id, reference: result.order.reference, pack_voided: @offline_pack.voided_at.present?, offline_cash_details: result.order.offline_cash_details },
            status: result.replayed ? :ok : :created
        rescue Commerce::CheckoutLock::Busy => e
          render_offline_busy(e)
        end

        def offline_pack_status
          raise Commerce::OfflineCash::WrongDevice unless params[:device_id] == @offline_pack.device_id

          status = if @offline_pack.voided_at
            "voided"
          elsif @offline_pack.closed_at
            "closed"
          else
            "open"
          end
          render json: {
            status: status,
            handoff_confirmed_at: @offline_pack.handoff_confirmed_at
          }
        end

        def close_offline_pack
          Commerce::OfflineCash::PackManager.close!(@offline_pack)
          head :no_content
        rescue Commerce::CheckoutLock::Busy => e
          render_offline_busy(e)
        end

        # The authenticated device confirms its sales are stopped and submits
        # the sealed journal (canonical {uuid, digest} list + digest). A
        # matching replay returns the prior ack without releasing stock. A
        # cashier can confirm after a manager void without re-releasing stock.
        # Authorization is the signed pack + seller + device; a revoked seller
        # can still confirm their own pack's stop.
        def handoff_offline_pack
          response.headers["Cache-Control"] = "private, no-store"
          attributes = params.permit(:device_id, :journal_digest, journal_entries: [:uuid, :digest])
          result = Commerce::OfflineCash::Handoff.call(pack: @offline_pack, actor: current_user,
            device_id: attributes[:device_id], journal_digest: attributes[:journal_digest],
            journal_entries: attributes[:journal_entries] || [])
          pack = result.pack.reload
          render json: {
            id: pack.id,
            handoff_confirmed_at: pack.handoff_confirmed_at,
            handoff_journal_digest: pack.handoff_journal_digest,
            journal_entry_count: Array(pack.handoff_journal_entries).size,
            replayed: result.replayed,
            after_void: pack.voided_at.present?
          }, status: result.replayed ? :ok : :created
        rescue Commerce::CheckoutLock::Busy => e
          render_offline_busy(e)
        end

        def void_offline_pack
          pack = OfflineCashPack.find_by(event: @event, id: params[:pack_id])
          return head :not_found unless pack

          Commerce::OfflineCash::PackManager.void!(pack, manager: current_user, reason: params[:reason])
          head :no_content
        rescue Commerce::CheckoutLock::Busy => e
          render_offline_busy(e)
        end

        # Organizer-visible list of packs that still block a tightening edit.
        # Requires `manage_inventory` so operators can see the same list the
        # tightening refusal returns.
        def blocking_offline_packs
          response.headers["Cache-Control"] = "private, no-store"
          affected = AgeRuleCutoffs::PackFence.affected_ticket_type_ids_for(@event.id)
          packs = @event.offline_cash_packs
            .where(handoff_confirmed_at: nil)
            .where("expires_at > ?", Time.current)
            .find_each.select do |pack|
              pack.blocks_tightening? && pack.lines.any? { |line| affected.include?(Integer(line.fetch("ticket_type_id"))) }
            end
          render json: {
            packs: packs.map do |pack|
              {
                id: pack.id, device_id: pack.device_id, sales_location: pack.sales_location,
                seller_id: pack.seller_id, pack_version: pack.pack_version,
                opens_at: pack.opens_at, expires_at: pack.expires_at,
                voided_at: pack.voided_at, closed_at: pack.closed_at
              }
            end
          }
        end

        MANAGER_REVIEW_PAGE_SIZE = 50

        # Organizer-visible list of offline cash journals routed to manager
        # reconciliation (no automatic admission): any mixed cart with a
        # post-cutoff or ambiguous line is kept here until finance resolves
        # it. Keyset-paginated on (created_at, id): pass the previous
        # response's `next_cursor` as `cursor` to continue. There is no page
        # ceiling, so no unresolved review is ever unreachable.
        def manager_review_offline_cash
          response.headers["Cache-Control"] = "private, no-store"
          scope = @event.orders
            .where("offline_cash_details -> 'manager_review' = 'true'::jsonb")
            .where(status: [:completed, :pending])
            .order(:created_at, :id)
          if params[:cursor].present?
            created_at, id = decode_manager_review_cursor(params[:cursor])
            return render json: { error: "cursor is invalid" }, status: :unprocessable_entity unless id

            scope = scope.where("(orders.created_at, orders.id) > (?, ?)", created_at, id)
          elsif params[:page].to_i > 1
            scope = scope.offset((params[:page].to_i - 1) * MANAGER_REVIEW_PAGE_SIZE)
          end
          rows = scope.limit(MANAGER_REVIEW_PAGE_SIZE + 1).to_a
          more = rows.size > MANAGER_REVIEW_PAGE_SIZE
          rows = rows.first(MANAGER_REVIEW_PAGE_SIZE)
          render json: {
            orders: rows.map do |order|
              {
                id: order.id, reference: order.reference,
                occurred_at: order.offline_cash_details&.dig("occurred_at"),
                decisions: order.offline_cash_details&.dig("per_line_decisions") || [],
                pack_id: order.offline_cash_details&.dig("pack_id"),
                total_cents: order.total_cents
              }
            end,
            page: [params[:page].to_i, 1].max, page_size: MANAGER_REVIEW_PAGE_SIZE,
            next_cursor: more ? encode_manager_review_cursor(rows.last) : nil
          }
        end

        # POST /api/v1/organizer/events/:event_id/box_office
        def create
          # The response carries live scan credentials; never let a shared cache keep it.
          response.headers["Cache-Control"] = "private, no-store"
          line_items = params[:line_items]
          unless line_items.is_a?(Array) && line_items.any?
            render json: { error: "line_items is required" }, status: :unprocessable_entity
            return
          end

          payment_method = params[:payment_method]
          unless %w[door_cash door_card].include?(payment_method)
            render json: { error: "payment_method must be 'door_cash' or 'door_card'" }, status: :unprocessable_entity
            return
          end

          if params.key?(:registration_answers) && !params[:registration_answers].nil? &&
              !params[:registration_answers].is_a?(ActionController::Parameters) && !params[:registration_answers].is_a?(Hash)
            render json: { error: "registration_answers must be an object" }, status: :unprocessable_entity
            return
          end

          buyer_name = params[:buyer_name].presence || "Walk-in"
          buyer_email = params[:buyer_email].presence || "walkin-#{SecureRandom.hex(4)}@boxoffice.local"

          if payment_method == "door_card"
            create_card_sale!(line_items: line_items, buyer_name: buyer_name, buyer_email: buyer_email)
            return
          end

          result = Commerce::CashSaleCreator.call(
            event: @event,
            user: current_user,
            parameters: params.permit(:buyer_name, :buyer_email, :buyer_phone, :payment_method, :seat_hold_token,
              :expected_total_cents, :admit_now, :sales_location, :id_check_capable, :id_check_outcome, :id_check_count,
              line_items: [:ticket_type_id, :quantity], registration_answers: {},
              id_check_scope: [:ticket_type_id, :admission_event_id, :outcome, :min_age, :rule_version, :service_day]),
            idempotency_key: request.headers["Idempotency-Key"],
            request: request
          )

          json = order_json(result.order)
          json[:scan_now] = result.scan_now_directive if result.scan_now_directive
          render json: json, status: result.replayed ? :ok : :created
        rescue CheckoutAttempt::Conflict => e
          payload = { error: e.message, reconciliation_required: e.recovery_required }
          payload[:terminal_state] = "failed" unless e.recovery_required
          render json: payload, status: :conflict
        rescue Commerce::CashSaleCreator::Conflict => e
          render json: { error: e.message }, status: :conflict
        rescue Commerce::CheckoutLock::Busy
          response.headers["Retry-After"] = Commerce::CheckoutLock::RETRY_AFTER_SECONDS.to_s
          render json: { error: Commerce::CheckoutLock::MESSAGE, code: Commerce::CheckoutLock::CODE }, status: :service_unavailable
        rescue Commerce::OrderCreator::PriceChanged => e
          payload = { error: e.message, code: "price_changed", reconciliation_required: !e.terminal_failure }
          payload[:terminal_state] = "failed" if e.terminal_failure
          render json: payload, status: :conflict
        rescue Commerce::OrderCreator::CheckoutError => e
          payload = { error: e.message, reconciliation_required: !e.terminal_failure }
          payload[:code] = "stock_unavailable" if e.is_a?(Commerce::OrderCreator::StockUnavailable)
          payload[:terminal_state] = "failed" if e.terminal_failure
          render json: payload, status: :unprocessable_entity
        rescue CardPresentPayments::Processor::ProcessingError => e
          attempt = e.attempt
          reconciliation_required = attempt && card_attempt_requires_reconciliation?(attempt)
          status = reconciliation_required ? :bad_gateway : :unprocessable_entity
          payload = {
            error: e.message,
            payment_status: attempt&.status,
            order_id: attempt&.order_id,
            reconciliation_required: reconciliation_required || false
          }
          payload[:terminal_state] = "failed" if attempt&.status_failed? && !reconciliation_required
          render json: payload, status: status
        end

        # GET /api/v1/organizer/events/:event_id/box_office/admission_context
        def admission_context
          response.headers["Cache-Control"] = "private, no-store"
          rows = Admissions::BoxOfficeContext.call(event: @event)
          render json: { rows: rows }
        end

        # GET /api/v1/organizer/events/:event_id/box_office/summary
        def summary
          orders = @event.orders.excluding_test_payments.where(source: "box_office")
          settled_orders = orders.where(status: [:completed, :partially_refunded, :refunded])
          financials = Commerce::LedgerTotals.call(settled_orders)

          render json: {
            total_orders: settled_orders.count,
            total_revenue_cents: financials[:net_cents],
            total_tickets: @event.tickets.where(order_id: settled_orders.select(:id)).where.not(status: :cancelled).count,
            by_payment_method: (%w[door_cash door_card] + Order::ONLINE_DOOR_CARD_METHODS).index_with { |method|
              Commerce::LedgerTotals.call(settled_orders.where(payment_method: method))[:net_cents]
            }
          }
        end

        # GET /api/v1/organizer/events/:event_id/box_office/recover
        # Server-side lost-response lookup by idempotency key for this event,
        # usable by any box-office-authorized staff member even after a tab closes.
        # Returns an explicit recovery state plus the filtered BoxOfficeReceipt
        # (never raw ticket credentials or display credentials).
        def recover
          response.headers["Cache-Control"] = "private, no-store"
          key = (request.headers["Idempotency-Key"].presence || params[:idempotency_key].presence).to_s.strip
          if key.blank?
            return render json: { error: "idempotency_key is required" }, status: :unprocessable_entity
          end
          if key.bytesize > 255
            return render json: { error: "Idempotency-Key is too long" }, status: :unprocessable_entity
          end

          order, card_attempt, checkout_attempt = find_recoverable_order(key)
          unless order
            state = if checkout_attempt&.status_rejected?
              "failed"
            elsif checkout_attempt
              "outcome_unknown"
            else
              "not_found"
            end
            return render json: {
              found: checkout_attempt.present?,
              state: state,
              reason: (state == "outcome_unknown" ? "in_progress" : nil),
              order_id: nil,
              reference: nil,
              status: nil,
              payment_method: nil,
              sales_location: nil,
              card_sale_accessible: false,
              card_present_payment: nil,
              receipt: nil
            }
          end

          state = recovery_state_for(order, card_attempt)
          render json: {
            found: true,
            state: state,
            order_id: order.id,
            reference: order.reference,
            status: order.status,
            payment_method: order.payment_method,
            sales_location: order.sales_location.presence || Event::UNSPECIFIED_BOX_OFFICE_LOCATION,
            card_sale_accessible: card_sale_accessible?(order),
            card_present_payment: card_attempt && {
              status: card_attempt.status,
              provider: card_attempt.provider,
              reconciliation_required: card_attempt_requires_reconciliation?(card_attempt, order: order)
            },
            receipt: state == "completed" ? Commerce::BoxOfficeReceipt.new(order).as_json(
              include_amount: can_view_order_amount?(order),
              can_set_email: can_set_walkin_email?(order)
            ) : nil
          }
        end

        # GET /api/v1/organizer/events/:event_id/box_office/drawer_report
        def drawer_report
          response.headers["Cache-Control"] = "private, no-store"
          report = build_drawer_report.call
          render json: report
        rescue Commerce::DrawerReport::InvalidFilter => e
          render json: { error: e.message }, status: :unprocessable_entity
        end

        # GET /api/v1/organizer/events/:event_id/box_office/drawer_report_export
        def drawer_report_export
          response.headers["Cache-Control"] = "private, no-store"
          builder = build_drawer_report
          rows = builder.csv_rows
          scope = can_view_all_drawers? ? "all" : "own"
          AuditLogger.record!(
            action: "box_office.drawer_report_exported",
            auditable: @event,
            actor: current_user,
            organization: current_organization,
            event: @event,
            metadata: { scope: scope, row_count: rows.size },
            request: request
          )
          stream_csv(
            filename: "#{@event.slug.presence || "event-#{@event.id}"}-drawer-report-#{Date.current.iso8601}.csv",
            header: Commerce::DrawerReport::CSV_HEADER,
            rows: rows
          )
        rescue Commerce::DrawerReport::InvalidFilter => e
          render json: { error: e.message }, status: :unprocessable_entity
        end

        private

        def encode_manager_review_cursor(order)
          Base64.urlsafe_encode64("#{order.created_at.utc.iso8601(6)}|#{order.id}", padding: false)
        end

        def decode_manager_review_cursor(cursor)
          timestamp, id = Base64.urlsafe_decode64(cursor.to_s).split("|", 2)
          id = Integer(id, 10)
          [Time.iso8601(timestamp), id]
        rescue ArgumentError, TypeError
          nil
        end

        def set_offline_pack
          response.headers["Cache-Control"] = "private, no-store"
          @offline_pack = Commerce::OfflineCash.find_pack(event_id: params[:event_id], seller: current_user,
            token: params[:pack_token])
        end

        def render_offline_error(error)
          status = case error
          when Commerce::OfflineCash::Forbidden then :forbidden
          when Commerce::OfflineCash::Conflict then :conflict
          else :unprocessable_entity
          end
          if error.is_a?(Commerce::OfflineCash::NeedsAttention)
            return render json: { code: "offline_cash_needs_attention", reason: error.reason, error: error.message }.compact,
              status: :conflict
          end

          code = error.is_a?(Commerce::OfflineCash::WrongDevice) ? "offline_cash_wrong_device" : "offline_cash_#{status}"
          render json: { code: code }, status: status
        end

        def render_offline_busy(_error)
          response.headers["Retry-After"] = Commerce::CheckoutLock::RETRY_AFTER_SECONDS.to_s
          render json: { code: Commerce::CheckoutLock::CODE }, status: :service_unavailable
        end

        def build_drawer_report
          can_all = can_view_all_drawers?
          Commerce::DrawerReport.new(
            event: @event,
            from: params[:from],
            to: params[:to],
            seller_id: can_all ? params[:seller_id] : current_user.id,
            location: params[:location],
            scope: can_all ? "all" : "own",
            list_offline_packs: can_manage_offline_packs?
          )
        end

        def can_manage_offline_packs?
          OrganizationAuthorization.allowed?(user: current_user, organization: current_organization,
            permission: :manage_inventory, event: @event)
        end

        def can_view_all_drawers?
          OrganizationAuthorization.allowed?(
            user: current_user,
            organization: current_organization,
            permission: :view_finance,
            event: @event
          )
        end

        def find_recoverable_order(key)
          # An offline upload of `box-office-<UUID>` is stored lowercase, so
          # match that key case-insensitively; other keys stay exact.
          cash_order = Commerce::OfflineCash.cash_order_matches(Commerce::OfflineCash.normalize_cash_sale_key(key), key, event: @event)
            .find { |candidate| candidate.event_id == @event.id && candidate.source == "box_office" }
          return [cash_order, nil] if cash_order

          card_attempt = @event.card_present_payment_attempts.includes(:order).find_by(idempotency_key: key)
          return [card_attempt.order, card_attempt] if card_attempt&.order&.source == "box_office"

          digests = %w[box-office-cash box-office-clover online-door].map { |namespace| Digest::SHA256.hexdigest("#{namespace}/#{key}") }
          attempts = CheckoutAttempt.includes(:order).where(checkout_key_digest: digests).to_a
          orders = @event.orders.where(source: "box_office")
          order = attempts.filter_map(&:order).find { |candidate| candidate.event_id == @event.id && candidate.source == "box_office" }
          order ||= orders.find_by(checkout_key_digest: digests.last)
          if order
            # The terminal attempt may have committed since the initial lookup.
            card_attempt = order.card_present_payment_attempts.find_by(idempotency_key: key) if order.payment_method == "door_card"
            return [order, card_attempt]
          end

          unattached = attempts.select { |attempt| attempt.order_id.nil? }
          [nil, nil, unattached.find(&:status_processing?) || unattached.first]
        end

        def recovery_state_for(order, card_attempt)
          return "outcome_unknown" if order.never_fulfilled?

          if card_attempt
            return "outcome_unknown" if card_attempt.status_initiated? || card_attempt.status_result_unknown?
            return "completed" if order.completed? || order.partially_refunded? || order.refunded?
            return "outcome_unknown" if card_attempt.status_succeeded?
            return "failed" if card_attempt.status_failed?

            return "pending_payment"
          end

          return "completed" if order.completed? || order.partially_refunded? || order.refunded?

          return "outcome_unknown" if order.payment_method == "door_card"

          if order.online_door_card?
            return "outcome_unknown" if order.payments.any? { |p| p.succeeded? || p.partially_refunded? || p.refunded? }
            return "pending_payment" if order.pending?
            return "failed" if Commerce::OnlineDoorSale.provider_closed?(order)

            return "outcome_unknown"
          end

          return "pending_payment" if order.pending?

          "failed"
        end

        def card_attempt_requires_reconciliation?(attempt, order: attempt.order)
          attempt.status_initiated? || attempt.status_result_unknown? ||
            (attempt.status_succeeded? && (order.never_fulfilled? || !(order.completed? || order.partially_refunded? || order.refunded?)))
        end

        def can_view_order_amount?(order)
          order.sold_by_id == current_user.id || can_view_all_drawers?
        end

        def can_set_walkin_email?(order)
          order.sold_by_id == current_user.id || OrganizationAuthorization.allowed?(
            user: current_user,
            organization: current_organization,
            permission: :manage_staff,
            event: @event
          )
        end

        def card_sale_accessible?(order)
          return false unless order.online_door_card?

          order.sold_by_id == current_user.id || OrganizationAuthorization.allowed?(
            user: current_user,
            organization: current_organization,
            permission: :manage_staff,
            event: @event
          )
        end

        def create_card_sale!(line_items:, buyer_name:, buyer_email:)
          idempotency_key = request.headers["Idempotency-Key"].to_s
          if idempotency_key.blank?
            render json: { error: "Idempotency-Key is required for card-present sales" }, status: :unprocessable_entity
            return
          end

          existing = CardPresentPaymentAttempt.find_by(idempotency_key: idempotency_key)
          if existing
            unless matching_existing_sale?(existing, line_items, params[:seat_hold_token])
              render json: { error: "Idempotency-Key was already used for a different sale" }, status: :conflict
              return
            end
            attempt = CardPresentPayments::Processor.call(
              order: existing.order,
              payment: existing.payment,
              account: existing.card_present_account,
              user: current_user,
              idempotency_key: idempotency_key,
              request: request
            )
            reloaded_order = attempt.order.reload
            if card_attempt_requires_reconciliation?(attempt, order: reloaded_order)
              render json: {
                error: "Card payment succeeded on the terminal but tickets were not issued. Do not charge again — ask a manager to reconcile this order.",
                payment_status: attempt.status,
                order_id: reloaded_order.id,
                reconciliation_required: true
              }, status: :bad_gateway
              return
            end
            render json: order_json(reloaded_order), status: :ok
            return
          end

          key_digest = Digest::SHA256.hexdigest("box-office-clover/#{idempotency_key}")
          sale_parameters = params.permit(:buyer_name, :buyer_email, :buyer_phone, :seat_hold_token,
            :expected_total_cents, :sales_location, line_items: [:ticket_type_id, :quantity], registration_answers: {}).to_h
          request_digest = CheckoutAttempt.fingerprint(event_id: @event.id, seller_id: current_user.id, parameters: sale_parameters)
          claim = CheckoutAttempt.claim!(key_digest: key_digest, request_digest: request_digest)

          account = current_organization.card_present_account
          unless account&.payment_ready? && CardPresentGateway.configured_for?(account)
            raise Commerce::OrderCreator::CheckoutError, "A verified Guam card-present account is required"
          end

          order = claim.attempt.order
          replayed = order.present?
          if replayed
            payment = order.payments.sole
          else
            resolved_location = @event.resolve_box_office_location(params[:sales_location])
            if resolved_location.nil?
              raise Commerce::OrderCreator::CheckoutError, "Unknown sales location for this event."
            end

            result = Commerce::OrderCreator.call(
              event: @event,
              line_items: line_items,
              buyer_email: buyer_email,
              buyer_name: buyer_name,
              buyer_phone: params[:buyer_phone],
              user: nil,
              sold_by: current_user,
              payment_required: true,
              payment_provider: account.provider,
              service_fee: false,
              source: "box_office",
              payment_method: "door_card",
              sales_location: resolved_location,
              seat_hold_token: params[:seat_hold_token],
              expected_total_cents: params[:expected_total_cents],
              # Optional for staff; any answers given are validated and kept.
              registration_answers: params[:registration_answers],
              checkout_attempt: claim.attempt, checkout_key_digest: key_digest,
              checkout_request_digest: request_digest, checkout_lease_token: claim.lease_token
            )
            order = result.order
            payment = result.payment
          end
          attempt = CardPresentPayments::Processor.call(
            order: order,
            payment: payment,
            account: account,
            user: current_user,
            idempotency_key: idempotency_key,
            request: request
          )
          render json: order_json(attempt.order.reload), status: replayed ? :ok : :created
        rescue Commerce::OrderCreator::CheckoutError => e
          e.terminal_failure = claim&.attempt&.reject!(claim.lease_token)
          raise
        end

        def matching_existing_sale?(attempt, line_items, seat_hold_token)
          return false unless attempt.organization_id == current_organization.id && attempt.event_id == @event.id &&
            attempt.initiated_by_user_id == current_user.id

          requested = line_items.each_with_object(Hash.new(0)) do |item, quantities|
            ticket_type_id = item[:ticket_type_id] || item["ticket_type_id"]
            quantity = (item[:quantity] || item["quantity"]).to_i
            quantities[ticket_type_id.to_i] += quantity
          end
          existing = attempt.order.order_items.group(:ticket_type_id).sum(:quantity)
          return false unless requested == existing

          submitted_session = Seating::Credential.find_session(seat_hold_token)
          submitted_session.nil? ? attempt.order.seat_hold_session.nil? : submitted_session.order_id == attempt.order_id
        end

        def set_event
          @event = find_organization_event(params[:event_id])
          return unless @event

          if %w[drawer_report drawer_report_export].include?(action_name)
            allowed = can_view_all_drawers? || OrganizationAuthorization.allowed?(
              user: current_user,
              organization: current_organization,
              permission: :box_office,
              event: @event
            )
            render json: { error: "You do not have permission to perform this action" }, status: :forbidden unless allowed
          elsif action_name == "void_offline_pack"
            authorize_organization!(:manage_inventory, event: @event)
          elsif action_name == "blocking_offline_packs"
            authorize_organization!(:manage_inventory, event: @event)
          elsif action_name == "manager_review_offline_cash"
            # Finance handles the reconciliation list even without
            # :manage_inventory (see design-p1.md:102 and OrganizationAuthorization).
            authorize_organization!(:view_finance, event: @event)
          else
            authorize_organization!(:box_office, event: @event)
          end
        end

        def order_json(order)
          receipt = Commerce::BoxOfficeReceipt.new(order).as_json
          {
            id: order.id,
            reference: order.reference,
            event_id: order.event_id,
            status: order.status,
            total_cents: order.total_cents,
            buyer_name: order.buyer_name,
            buyer_email: order.public_buyer_email,
            source: order.source,
            payment_method: order.payment_method,
            sales_location: order.sales_location.presence || Event::UNSPECIFIED_BOX_OFFICE_LOCATION,
            seller_name: receipt[:seller_name],
            admitted: receipt[:admitted],
            admitted_count: receipt[:admitted_count],
            completed_at: order.completed_at,
            test_payment: order.test_payment?,
            receipt: receipt,
            card_present_payment: order.card_present_payment_attempts.order(:id).last&.then { |attempt|
              {
                status: attempt.status,
                provider: attempt.provider,
                reconciliation_required: card_attempt_requires_reconciliation?(attempt, order: order)
              }
            },
            tickets: order.tickets.includes(:ticket_type,
              event_seat: { venue_seat: { seating_row: :seating_section } }).order(:id).map { |t|
              {
                id: t.id,
                scan_credential: t.scan_credential,
                display_credential: t.display_credential,
                status: t.status,
                checked_in_at: t.checked_in_at,
                attendee_name: t.attendee_name,
                seat: t.event_seat && { id: t.event_seat_id, display_label: t.seat_label },
                ticket_type: { id: t.ticket_type.id, name: t.ticket_type.name, price_cents: t.ticket_type.price_cents }
              }
            }
          }
        end
      end
    end
  end
end

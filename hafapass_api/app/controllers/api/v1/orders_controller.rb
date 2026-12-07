# frozen_string_literal: true

class Api::V1::OrdersController < ApplicationController
  prepend_before_action :ensure_public_checkout_event, only: :create
  CHECKOUT_DIGEST_FIELDS = %w[event_id buyer_email buyer_name buyer_phone line_items promo_code_id promo_code catalog_items
    registration_answers waiver_acceptances referral_code attribution waitlist_offer_token seat_hold_token
    terms_accepted terms_version live_money_proof marketing_opt_in expected_total_cents attendee_assignments waiting_room_token].freeze
  skip_before_action :authenticate_user!, only: [
    :create, :show, :receipt, :payment_resume, :cancel, :resend, :event_change_response, :rotate_scan, :cancel_ticket,
    :create_transfer, :cancel_transfer, :exchange_seat
  ]
  before_action :optional_authenticate_user!, only: [
    :show, :receipt, :payment_resume, :cancel, :resend, :event_change_response, :rotate_scan, :cancel_ticket,
    :create_transfer, :cancel_transfer, :exchange_seat
  ]
  before_action :set_accessible_order, only: [
    :show, :receipt, :payment_resume, :cancel, :resend, :event_change_response, :rotate_scan, :cancel_ticket,
    :create_transfer, :cancel_transfer, :exchange_seat
  ]

  def create
    response.headers["Cache-Control"] = "private, no-store"
    checkout_key = params[:checkout_key].presence
    if checkout_key && (!checkout_key.is_a?(String) || !checkout_key.match?(/\A[0-9a-f]{64}\z/))
      return render json: { error: "Checkout recovery key is invalid", checkout_recovery_required: true }, status: :unprocessable_entity
    end
    # Normalize and bound optional age acknowledgement before claiming or locking.
    # Absent or inactive fields are omitted from the canonical digest so outgoing
    # direct, waiting-room, and already-reserved requests keep exact prior fingerprints.
    normalized_age_acknowledgement = AgeRestrictions::Acknowledgement.normalize(params.to_unsafe_h["age_acknowledgement"])

    # Claim before any validation. A final rejected key can never be revived by
    # an earlier request which has not yet reached inventory reservation.
    checkout_digest = if checkout_key
      # Parameter wrapping follows the Order schema; it must not change a
      # previously issued recovery identity when unrelated columns are added.
      canonical = params.to_unsafe_h.slice(*CHECKOUT_DIGEST_FIELDS)
      canonical["age_acknowledgement"] = normalized_age_acknowledgement if normalized_age_acknowledgement
      canonical["authenticated_buyer_id"] = @current_user&.id
      Digest::SHA256.hexdigest(JSON.generate(canonical_checkout_request(canonical)))
    end
    key_digest = Digest::SHA256.hexdigest(checkout_key) if checkout_key
    event = @public_checkout_event

    CheckoutWaitingRooms::Admission.preflight!(event: event, token: params[:waiting_room_token],
      key_digest: key_digest, request_digest: checkout_digest, seat_hold_token: params[:seat_hold_token], user: @current_user,
      line_items: params[:line_items], catalog_items: params[:catalog_items])
    @checkout_claim = CheckoutAttempt.claim!(key_digest: key_digest, request_digest: checkout_digest) if key_digest
    existing_order = @checkout_claim&.attempt&.order

    if Rails.env.production? && !PolicyRegistry.production_approved?
      return render_checkout_rejection("Checkout is unavailable until the current policy register is approved", status: :service_unavailable)
    end

    # Production's one sales gate: HåfaPass verified the organizer and has not
    # paused the event. Not tied to deploys or event edits.
    if !existing_order && !event.organizer_sales_verified?
      return render_checkout_rejection("Tickets for this event are not on sale yet", status: :service_unavailable)
    end

    unless existing_order
      unless params[:buyer_email].present? && params[:buyer_name].present?
        render_checkout_rejection("buyer_email and buyer_name are required", status: :unprocessable_entity)
        return
      end

      unless ActiveModel::Type::Boolean.new.cast(params[:terms_accepted]) &&
          params[:terms_version].to_s == PolicyRegistry.buyer_terms[:version]
        return render_checkout_rejection("Accept the current HåfaPass buyer terms before checkout", status: :unprocessable_entity)
      end

      proof_authorization = proof_authorization_for(event)
      if event.live_money_proof_candidate? && proof_authorization.nil?
        return render_checkout_rejection("An approved administrator live-money proof authorization is required", status: :forbidden)
      end
    end
    buyer_terms = PolicyRegistry.buyer_terms
    expected_required_waiver_ids = if request.request_parameters.key?("required_waiver_ids")
      request.request_parameters["required_waiver_ids"]
    elsif params.key?(:required_waiver_ids)
      params[:required_waiver_ids]
    end
    result = Commerce::OrderCreator.call(
      event: event,
      checkout_key_digest: key_digest,
      checkout_request_digest: checkout_digest,
      checkout_attempt: @checkout_claim&.attempt,
      checkout_lease_token: @checkout_claim&.lease_token,
      expected_total_cents: params[:expected_total_cents],
      client_quote_required: true,
      checkout_ip_digest: Commerce::CheckoutIpDigest.call(ClientIp.bucket(request.env)),
      enforce_buyer_limits: true,
      line_items: params[:line_items],
      buyer_email: params[:buyer_email],
      buyer_name: params[:buyer_name],
      buyer_phone: params[:buyer_phone],
      marketing_opt_in: [true, "true", 1, "1"].include?(params[:marketing_opt_in]),
      platform_opt_in_at: params[:platform_opt_in] == true ? Time.current : nil,
      user: @current_user,
      promo_code_id: params[:promo_code_id],
      promo_code: params[:promo_code],
      catalog_items: params[:catalog_items],
      registration_answers: params[:registration_answers],
      attendee_assignments: params[:attendee_assignments],
      require_registration_answers: true,
      waiver_acceptances: params[:waiver_acceptances],
      expected_required_waiver_ids: expected_required_waiver_ids,
      age_acknowledgement: normalized_age_acknowledgement,
      request_ip: request.remote_ip,
      request_user_agent: request.user_agent.to_s.first(500),
      referral_code: params[:referral_code],
      attribution: params[:attribution],
      waitlist_offer_token: params[:waitlist_offer_token],
      waiting_room_token: params[:waiting_room_token],
      seat_hold_token: params[:seat_hold_token],
      buyer_terms_version: buyer_terms[:version],
      buyer_terms_digest: buyer_terms[:digest],
      buyer_terms_accepted_at: Time.current,
      live_money_proof_authorization: proof_authorization,
      locale: request_locale
    )

    if result.order.platform_opt_in_at
      begin
        ActiveRecord.after_all_transactions_commit do
          CheckoutSubscriptionJob.perform_later(result.order.id, consent_at: result.order.platform_opt_in_at.iso8601(6), ip: request.remote_ip, user_agent: request.user_agent.to_s.first(500))
        end
      rescue StandardError => error
        Rails.logger.warn("Platform subscription enqueue skipped: #{error.class}")
      end
    end
    response_payload = OrderPresenter.call(
      result.order,
      include_tickets: result.payment_intent.nil?,
      guest_access_token: result.guest_access_token
    ).merge(
      payment_mode: result.payment&.provider_environment || StripeService.payment_mode
    )
    if result.payment_intent
      response_payload.merge!(
        client_secret: result.payment_intent.client_secret,
        stripe_publishable_key: StripeService.publishable_key(payment: result.payment),
        stripe_account: result.payment&.provider_account_id
      )
    end

    render json: response_payload, status: :created
  rescue CheckoutWaitingRooms::Admission::Required
    render_checkout_rejection(I18n.t(:admission_required, scope: :checkout_waiting_room, locale: request_locale),
      status: :conflict, code: CheckoutWaitingRooms::Admission::CODE, checkout_recovery_required: false)
  rescue Commerce::CheckoutLock::Busy
    response.headers["Retry-After"] = Commerce::CheckoutLock::RETRY_AFTER_SECONDS.to_s
    render json: { error: Commerce::CheckoutLock::MESSAGE, code: Commerce::CheckoutLock::CODE }, status: :service_unavailable
  rescue Commerce::OrderCreator::PriceChanged => e
    render_checkout_rejection(e.message, status: :conflict, code: "price_changed", **e.details)
  rescue Commerce::OrderCreator::SalesClosed => e
    render_checkout_rejection(e.message, status: :conflict, code: "sales_closed", **e.details)
  rescue Commerce::OrderCreator::AttendeeGroupingChanged => e
    render_checkout_rejection(e.message, status: :unprocessable_entity, code: "attendee_grouping_changed")
  rescue Commerce::PublicPassAvailability::Unavailable => e
    render_checkout_rejection(e.message, status: :unprocessable_entity, code: Commerce::PublicPassAvailability::CODE)
  rescue Commerce::OrderCreator::AgeConfirmationRefreshRequired => e
    render_checkout_rejection(e.message, status: :unprocessable_entity, code: AgeRestrictions::Resolver::REFRESH_REQUIRED_CODE)
  rescue AgeRestrictions::Acknowledgement::InvalidError => e
    render_checkout_rejection(e.message, status: :unprocessable_entity)
  rescue Commerce::OrderCreator::CheckoutError, Commerce::PaymentRecovery::RecoveryError => e
    render_checkout_rejection(e.message, status: :unprocessable_entity, code: (e.code if e.respond_to?(:code)))
  rescue CheckoutAttempt::Conflict => e
    render json: { error: e.message, checkout_recovery_required: e.recovery_required }, status: :unprocessable_entity
  rescue LiveMoneyProofAuthorizations::Manager::AuthorizationError => e
    render_checkout_rejection(e.message, status: :unprocessable_entity)
  rescue LivePilot::InventoryLimitError => e
    render_checkout_rejection(e.message, status: :unprocessable_entity)
  end

  def render_checkout_rejection(message, status:, code: nil, **details)
    payload = { error: message }.merge(details)
    payload[:code] = code if code
    if @checkout_claim
      fenced = @checkout_claim.attempt.reject!(@checkout_claim.lease_token)
      payload[:checkout_recovery_required] = !fenced
    end
    render json: payload, status: status
  end
  private :render_checkout_rejection

  def show
    response.headers["Cache-Control"] = "private, no-store"
    render json: OrderPresenter.call(
      @order,
      include_event_update: true,
      include_tickets: @order.completed? || @order.partially_refunded? || @order.refunded? || @order.cancelled?
    )
  end

  def receipt
    return render json: { error: "Order not found" }, status: :not_found unless @order.receipt_available?

    response.headers["Cache-Control"] = "private, no-store"
    send_data ReceiptPdfGenerator.new(@order).generate,
      filename: "hafapass-receipt-#{@order.reference}.pdf", type: "application/pdf", disposition: "attachment"
  end

  def payment_resume
    buyer_authorized = (@order.user_id.present? && @order.user_id == @current_user&.id) ||
      GuestOrderAccess.find(guest_access_token)&.id == @order.id
    return render json: { error: "Order not found" }, status: :not_found unless buyer_authorized

    recovery = Commerce::PaymentRecovery.call(order: @order)
    payload = OrderPresenter.call(recovery.order).merge(payment_state: recovery.payment_state,
      payment_mode: @order.payments.order(:id).last&.provider_environment)
    if recovery.payment_intent
      payload.merge!(client_secret: recovery.payment_intent.client_secret,
        stripe_publishable_key: recovery.publishable_key,
        stripe_account: @order.payments.order(:id).last.provider_account_id)
    end
    render json: payload
  rescue Commerce::PaymentRecovery::RecoveryError => e
    render json: { error: e.message }, status: :unprocessable_entity
  end

  def canonical_checkout_request(value)
    case value
    when Hash then value.keys.sort.to_h { |key| [key, canonical_checkout_request(value[key])] }
    when Array then value.map { |entry| canonical_checkout_request(entry) }
    else value
    end
  end
  private :canonical_checkout_request

  def proof_authorization_for(event)
    return unless event.live_money_proof_candidate?
    return unless ActiveModel::Type::Boolean.new.cast(params[:live_money_proof]) && @current_user&.admin?

    LiveMoneyProofAuthorizations::Manager.find_available(
      event: event, user: @current_user, buyer_email: params[:buyer_email]
    )
  end
  private :proof_authorization_for

  def cancel
    if @order.online_door_card?
      return render json: { error: "Ask the event box office to cancel this payment." }, status: :unprocessable_content
    end

    Commerce::OrderLifecycle.cancel!(@order)
    render json: { status: "cancelled" }, status: :ok
  rescue Commerce::OrderLifecycle::InvalidTransition => e
    render json: { error: e.message }, status: :unprocessable_entity
  end

  def resend
    delivery = FulfillmentResender.call(order: @order, requested_by: @current_user)
    render json: { message: "Ticket email request saved", delivery_id: delivery.id }, status: :accepted
  rescue FulfillmentResender::Unconfirmed => e
    render json: { error: e.message, reconciliation_required: true }, status: :conflict
  rescue FulfillmentResender::Cooldown => e
    render json: { error: e.message }, status: :too_many_requests
  rescue FulfillmentResender::NotAvailable => e
    render json: { error: e.message }, status: :unprocessable_entity
  end

  def rotate_scan
    ticket = @order.tickets.find_by(id: params[:ticket_id])
    return render json: { error: "Ticket not found" }, status: :not_found unless ticket
    return render json: { error: "This ticket belongs to its new holder" }, status: :forbidden unless controls_ticket?(ticket)

    rotated = ticket.with_entry_lock do
      next false unless controls_ticket?(ticket)
      next false unless ticket.issued? && !ticket.order.ticket_access_blocked?

      ticket.rotate_scan_credential!
      true
    end
    return render json: { error: "Only active tickets can refresh their entry code" }, status: :unprocessable_entity unless rotated

    render json: { scan_credential: ticket.scan_credential }
  end

  def cancel_ticket
    ticket = @order.tickets.find_by(id: params[:ticket_id])
    return render json: { error: "Ticket not found" }, status: :not_found unless ticket
    return render json: { error: "Transferred tickets are controlled by their current holder" }, status: :forbidden unless controls_ticket?(ticket)
    if ticket.pass_child?
      return render json: { error: "Multi-night pass tickets cannot be cancelled one night at a time" },
        status: :unprocessable_entity
    end
    if ticket.cancelled? && (key = request.headers["Idempotency-Key"].presence)
      previous = @order.refunds.find_by(idempotency_key: key, reason: "buyer_ticket_cancellation")
      if previous && previous.refund_tickets.pluck(:ticket_id) == [ticket.id]
        return render json: Commerce::RefundOutcome.call(order: @order, idempotency_key: key).merge(
          order: OrderPresenter.call(@order.reload, include_tickets: true)
        ), status: :created
      end
    end
    return render json: { error: "Ticket is already cancelled" }, status: :unprocessable_entity if ticket.cancelled?
    return render json: { error: "Used or transferred tickets cannot be cancelled" }, status: :unprocessable_entity unless ticket.issued?

    if ticket.refundable_cents.zero?
      cancel_free_ticket!(ticket, reason: "buyer_cancelled")
      return render json: OrderPresenter.call(@order.reload, include_tickets: true)
    end

    if @order.event.postponed?
      eligibility = EventChangeRefundEligibility.call(order: @order, change: latest_buyer_visible_change)
      unless eligibility.eligible? && eligibility.tickets.include?(ticket)
        return render json: { error: eligibility.message || EventChangeRefundEligibility::MESSAGES.fetch("no_tickets"),
          code: eligibility.reason || "no_tickets" }, status: :unprocessable_entity
      end
    elsif !@order.event.cancelled?
      return render json: { error: "Paid self-service refunds are available after an event is cancelled or postponed" },
        status: :unprocessable_entity
    end

    idempotency_key = request.headers["Idempotency-Key"].presence
    return render json: { error: "Idempotency-Key header is required" }, status: :unprocessable_entity unless idempotency_key

    refund = Commerce::RefundCreator.call(
      order: @order,
      tickets: [ticket],
      reason: "buyer_ticket_cancellation",
      requested_by: @current_user,
      idempotency_key: idempotency_key
    )
    render json: Commerce::RefundOutcome.call(order: @order, idempotency_key: refund.idempotency_key).merge(
      order: OrderPresenter.call(@order.reload, include_tickets: true)
    ), status: :created
  rescue Commerce::RefundCreator::RefundError => e
    render json: { error: e.message }.merge(
      Commerce::RefundOutcome.call(order: @order, idempotency_key: request.headers["Idempotency-Key"])
    ), status: :unprocessable_entity
  end

  def create_transfer
    ticket = transferable_order_ticket
    return unless ticket

    transfer = TicketTransfers::Manager.create!(
      ticket: ticket,
      recipient_email: params[:recipient_email],
      recipient_name: params[:recipient_name],
      initiated_by: @current_user,
      locale: request_locale
    )
    render json: transfer_json(transfer), status: :created
  rescue TicketTransfers::Manager::TransferError => e
    render json: { error: e.message }, status: :unprocessable_entity
  end

  def cancel_transfer
    ticket = transferable_order_ticket
    return unless ticket

    transfer = ticket.ticket_transfers.pending.first
    return render json: { error: "Pending transfer not found" }, status: :not_found unless transfer

    TicketTransfers::Manager.cancel!(transfer, initiated_by: @current_user)
    render json: transfer_json(transfer)
  rescue TicketTransfers::Manager::TransferError => e
    render json: { error: e.message }, status: :unprocessable_entity
  end

  def exchange_seat
    ticket = @order.tickets.find_by(id: params[:ticket_id])
    return render json: { error: "Ticket not found" }, status: :not_found unless ticket
    return render json: { error: "This ticket belongs to its new holder" }, status: :forbidden unless controls_ticket?(ticket)

    target = ticket.event.event_seating_configuration&.event_seats&.find_by(id: params[:event_seat_id])
    return render json: { error: "Seat not found" }, status: :not_found unless target

    Seating::SeatExchange.call(
      ticket: ticket,
      target_event_seat: target,
      actor: @current_user,
      accessibility_attested: params[:accessibility_attested]
    )
    render json: OrderPresenter.call(@order.reload, include_tickets: true)
  rescue Seating::SeatExchange::ExchangeError => e
    render json: { error: e.message }, status: :unprocessable_entity
  end

  def event_change_response
    change = @order.event.event_changes.buyer_visible.find_by(id: params[:event_change_id])
    return render json: { error: "Event change not found" }, status: :not_found unless change

    decision = params[:decision].to_s
    unless EventChangeResponse::DECISIONS.include?(decision)
      return render json: { error: "Decision must be accepted or refund_requested" }, status: :unprocessable_entity
    end

    existing_response = change.event_change_responses.find_by(order: @order)
    if existing_response && existing_response.decision != decision
      return render json: { error: "This event-change response has already been recorded" }, status: :unprocessable_entity
    end

    if decision == "refund_requested"
      idempotency_key = request.headers["Idempotency-Key"].presence
      return render json: { error: "Idempotency-Key header is required" }, status: :unprocessable_entity unless idempotency_key
    end

    # A recorded request keeps the window it was made in for the tickets it
    # named, so a retry after a failed provider refund is judged at the
    # original response time; anything else is judged now.
    eligibility = if existing_response
      EventChangeRefundEligibility.for_recorded_request(order: @order, change: change, response: existing_response)
    else
      EventChangeRefundEligibility.call(order: @order, change: change)
    end
    unless existing_response || eligibility.order_predates_change
      return render json: { error: EventChangeRefundEligibility::MESSAGES.fetch("ordered_after_change"),
        code: "ordered_after_change" }, status: :unprocessable_entity
    end
    replay = existing_response && decision == "refund_requested" && @order.refunds.exists?(idempotency_key: idempotency_key)
    if decision == "refund_requested" && !eligibility.eligible? && !replay
      return render json: { error: eligibility.message, code: eligibility.reason }, status: :unprocessable_entity
    end

    response = existing_response || EventChangeResponse.transaction do
      recorded_response = change.event_change_responses.create!(
        order: @order, decision: decision, responded_at: Time.current,
        requested_ticket_ids: decision == "refund_requested" ? eligibility.tickets.map(&:id) : [])
      if decision == "refund_requested"
        AuditLogger.record!(action: "refund.buyer_requested", auditable: recorded_response,
          actor: @current_user, organization: @order.event.organization, event: @order.event,
          source: @current_user&.admin? ? "admin" : "user", outcome: "requested",
          deduplication_key: "event_change_response:#{recorded_response.id}:refund_requested",
          metadata: { order_id: @order.id, event_change_id: change.id }, request: request)
      end
      recorded_response
    end

    if decision == "refund_requested"
      refundable_tickets = eligibility.tickets
      paid_tickets = refundable_tickets.select { |ticket| ticket.refundable_cents.positive? }
      free_tickets = refundable_tickets - paid_tickets
      Commerce::RefundCreator.call(
        order: @order,
        tickets: paid_tickets,
        reason: "event_change_refund",
        requested_by: @current_user,
        idempotency_key: idempotency_key
      ) if paid_tickets.any?
      free_tickets.each do |ticket|
        cancel_free_ticket!(ticket, reason: "event_change_refund")
      end
    end

    outcome = decision == "refund_requested" ? Commerce::RefundOutcome.call(order: @order, idempotency_key: idempotency_key) : {}
    render json: { decision: response.decision, order: OrderPresenter.call(@order.reload, include_tickets: true) }.merge(outcome)
  rescue ActiveRecord::RecordNotUnique
    render json: { error: "This event-change response has already been recorded" }, status: :unprocessable_entity
  rescue ActiveRecord::RecordInvalid => e
    render json: { errors: e.record.errors.full_messages }, status: :unprocessable_entity
  rescue Commerce::RefundCreator::RefundError => e
    render json: { error: e.message }.merge(
      Commerce::RefundOutcome.call(order: @order, idempotency_key: request.headers["Idempotency-Key"])
    ), status: :unprocessable_entity
  end

  private

  def ensure_public_checkout_event
    optional_authenticate_user!
    @public_checkout_event = checkout_event_scope.find_by(id: params[:event_id])
    return if @public_checkout_event

    response.headers["Cache-Control"] = "private, no-store"
    render json: { error: "Event not found" }, status: :not_found
  end

  def checkout_event_scope
    if ActiveModel::Type::Boolean.new.cast(params[:live_money_proof]) && @current_user&.admin?
      Event.published.where(live_money_proof_candidate: true)
    else
      Event.publicly_visible.published
    end
  end

  def transferable_order_ticket
    ticket = @order.tickets.find_by(id: params[:ticket_id])
    return render(json: { error: "Ticket not found" }, status: :not_found) unless ticket
    return ticket if controls_ticket?(ticket)

    render json: { error: "This ticket belongs to its new holder" }, status: :forbidden
    nil
  end

  def latest_buyer_visible_change
    @order.event.event_changes.buyer_visible.order(occurred_at: :desc, id: :desc).first
  end

  def controls_ticket?(ticket)
    ticket.holder_user_id.blank? || ticket.holder_user_id == @current_user&.id
  end

  def transfer_json(transfer)
    {
      id: transfer.id,
      ticket_id: transfer.ticket_id,
      recipient_email: transfer.recipient_email,
      recipient_name: transfer.recipient_name,
      status: transfer.status,
      expires_at: transfer.expires_at
    }
  end

  def cancel_free_ticket!(ticket, reason:)
    if ticket.pass_child?
      raise Commerce::RefundCreator::RefundError, "Multi-night pass tickets cannot be cancelled one night at a time"
    end
    return cancel_free_pass!(ticket, reason: reason) if ticket.pass_parent?

    ticket.with_entry_lock do
      unless controls_ticket?(ticket)
        raise Commerce::RefundCreator::RefundError, "Transferred tickets are controlled by their current holder"
      end
      raise Commerce::RefundCreator::RefundError, "Only unused active tickets can be cancelled" unless ticket.issued?

      ticket.release_inventory!
      ticket.update!(
        status: :cancelled,
        cancelled_at: Time.current,
        cancellation_reason: reason,
        scan_credential_version: ticket.scan_credential_version + 1
      )
      unless ticket.order.tickets.where.not(id: ticket.id).where.not(status: :cancelled).exists?
        ticket.order.update!(status: :cancelled)
        AuditLogger.record!(action: "order.cancelled", auditable: ticket.order, actor: @current_user,
          organization: ticket.event.organization, event: ticket.event, outcome: "succeeded",
          deduplication_key: "order:#{ticket.order_id}:cancelled",
          after_data: { status: "cancelled" }, metadata: { reason: reason }, request: request)
      end
    end
    ticket.event.notify_waitlist_if_available
  end

  def cancel_free_pass!(ticket, reason:)
    Ticket.transaction do
      ticket.event.organization.lock!("FOR NO KEY UPDATE")
      ticket.event.lock!
      ticket.order.with_lock do
        group = ticket.order.tickets
          .where(id: ticket.id)
          .or(ticket.order.tickets.where(parent_ticket_id: ticket.id))
          .order(:id)
          .lock
          .to_a
        locked_parent = group.find { |item| item.id == ticket.id }
        children = group.reject { |item| item.id == ticket.id }

        unless controls_ticket?(locked_parent)
          raise Commerce::RefundCreator::RefundError, "Transferred tickets are controlled by their current holder"
        end
        raise Commerce::RefundCreator::RefundError, "Only unused active tickets can be cancelled" unless locked_parent.issued?
        if locked_parent.previously_admitted? || children.any?(&:previously_admitted?)
          raise Commerce::RefundCreator::RefundError, "Pass has already been used on one or more nights and cannot be cancelled"
        end

        now = Time.current
        locked_parent.release_inventory!
        locked_parent.update!(
          status: :cancelled,
          cancelled_at: now,
          cancellation_reason: reason,
          scan_credential_version: locked_parent.scan_credential_version + 1
        )
        children.each do |child|
          next if child.cancelled?

          child.update!(
            status: :cancelled,
            cancelled_at: now,
            cancellation_reason: reason,
            scan_credential_version: child.scan_credential_version + 1
          )
        end
        cancelled_ids = group.map(&:id)
        unless locked_parent.order.tickets.where.not(id: cancelled_ids).where.not(status: :cancelled).exists?
          locked_parent.order.update!(status: :cancelled)
          AuditLogger.record!(action: "order.cancelled", auditable: locked_parent.order, actor: @current_user,
            organization: locked_parent.event.organization, event: locked_parent.event, outcome: "succeeded",
            deduplication_key: "order:#{locked_parent.order_id}:cancelled",
            after_data: { status: "cancelled" }, metadata: { reason: reason }, request: request)
        end
      end
    end
    ticket.event.notify_waitlist_if_available
  end

  def set_accessible_order
    response.headers["Cache-Control"] = "private, no-store" if %w[show receipt].include?(action_name)
    order = Order.find_by(id: params[:id])
    # Administrators may look at an order and resend its tickets for support,
    # but never act as the buyer (refunds, cancellations, transfers, seats, QR).
    authorized = order && (
      (@current_user&.admin? && %w[show resend].include?(action_name)) ||
      (order.user_id.present? && order.user_id == @current_user&.id) ||
      GuestOrderAccess.find(guest_access_token)&.id == order.id
    )
    return @order = order if authorized

    render json: { error: "Order not found" }, status: :not_found
  end

  def guest_access_token
    request.headers["X-Guest-Order-Token"].presence || (params[:guest_token].presence if action_name == "show")
  end
end

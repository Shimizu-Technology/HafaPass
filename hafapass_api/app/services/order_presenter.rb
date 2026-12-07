# frozen_string_literal: true

class OrderPresenter
  def self.call(order, include_tickets: order.completed?, guest_access_token: nil, include_event_update: false)
    new(order, include_tickets: include_tickets, guest_access_token: guest_access_token, include_event_update: include_event_update).call
  end

  def initialize(order, include_tickets:, guest_access_token:, include_event_update: false)
    @order = order
    @include_tickets = include_tickets
    @guest_access_token = guest_access_token
    @include_event_update = include_event_update
    @policy_approval = AgeRestrictions::Resolver.read_only_policy_approval
  end

  def call
    {
      id: order.id,
      reference: order.reference,
      event_id: order.event_id,
      status: order.status,
      currency: order.currency,
      subtotal_cents: order.subtotal_cents,
      service_fee_cents: order.service_fee_cents,
      processing_fee_bearer: order.processing_fee_bearer_snapshot,
      discount_cents: order.discount_cents,
      total_cents: order.total_cents,
      refunded_cents: order.refunded_cents,
      refundable_cents: order.refundable_cents,
      buyer_email: order.public_buyer_email,
      buyer_name: order.buyer_name,
      buyer_phone: order.buyer_phone,
      completed_at: order.completed_at,
      created_at: order.created_at,
      expires_at: order.expires_at,
      # Measured on the server so a buyer's skewed phone clock can't end
      # (or extend) the hold countdown early.
      expires_in_seconds: order.expires_at && [(order.expires_at - Time.current).ceil, 0].max,
      wallet_type: order.wallet_type,
      guest_access_token: guest_access_token,
      payment_status: latest_payment&.status,
      payment_environment: order.payment_environment,
      receipt_available: order.receipt_available?,
      payment_state: latest_payment&.provider_payload.to_h["status"],
      payment_method: payment_method_json,
      refund_history: refund_history_json,
      buyer_status: order.buyer_status,
      payment_resumable: order.pending? && latest_payment&.provider == "stripe" &&
        latest_payment&.provider_payment_id.present? && latest_payment&.pending? &&
        order.expires_at&.future? && latest_payment&.provider_payload.to_h["status"] != "processing",
      confirmation_delivery: confirmation_delivery,
      ticket_access_blocked: order.ticket_access_blocked? || order.full_refund_pending?,
      promo_code: order.promo_code ? { id: order.promo_code.id, code: order.promo_code.code } : nil,
      event: event_json,
      seller: SellerIdentity.for_event(order.event).as_json,
      age_disclosure: AgeRestrictions::Presenter.for_order(
        order,
        tickets: presented_tickets.presence,
        policy_approval: @policy_approval
      ),
      latest_event_change: latest_event_change_json,
      latest_event_update: latest_event_update_json,
      cancellation_refund: cancellation_refund_json,
      order_items: ordered_order_items.map { |item| order_item_json(item) },
      tickets: include_tickets ? top_level_tickets.map { |ticket| ticket_json(ticket) } : []
    }.compact
  end

  private

  attr_reader :order, :include_tickets, :guest_access_token

  def cancellation_refund_json
    return unless order.event.cancelled?

    succeeded = order.refunds.succeeded.order(succeeded_at: :desc, id: :desc).first
    item = order.event.event_cancellation_refund_run&.items&.find_by(order: order)
    return unless succeeded || item || ((order.completed? || order.partially_refunded?) && order.total_cents.positive?)

    status = if succeeded && (order.refunded? || item&.refunded?)
      "refunded"
    elsif item&.needs_manual?
      order.payment_method == "door_card" ? "needs_card_return" : "needs_cash_return"
    elsif item&.failed?
      "needs_attention"
    elsif item&.waiting_on_dispute?
      "awaiting_dispute"
    elsif item&.skipped?
      "resolved"
    elsif !item && (order.completed? || order.partially_refunded?)
      "not_started"
    else
      "processing"
    end
    { status: status,
      amount_cents: status == "refunded" ? (order.refund_amount_cents.positive? ? order.refund_amount_cents : order.refunded_cents) :
        item&.amount_cents || succeeded&.amount_cents,
      refunded_at: succeeded&.succeeded_at, payment_method: order.payment_method }
  end

  def event_json
    event = order.event
    {
      id: event.id,
      title: event.title,
      slug: event.slug,
      status: event.status,
      venue_name: event.venue_name,
      venue_address: event.venue_address,
      venue_city: event.venue_city,
      **(VenueDirections.public_location(event).then do |loc|
        {
          latitude: loc&.latitude,
          longitude: loc&.longitude,
          getting_there_notes: loc&.getting_there_notes
        }
      end),
      starts_at: event.starts_at,
      ends_at: event.ends_at,
      doors_open_at: event.doors_open_at,
      timezone: event.timezone,
      transfers_enabled: event.transfers_available?,
      assigned_seating: event.assigned_seating?,
      cover_image_url: event.cover_image_url,
      image_asset_host: S3Service.public_asset_host
    }
  end

  def latest_event_update_json
    return unless @include_event_update && (order.completed? || order.partially_refunded?)

    nights = order.tickets.where.not(parent_ticket_id: nil).where(status: %i[issued checked_in]).distinct.pluck(:event_id)
    EventUpdate.latest_for(order.event_id, included_event_ids: nights)
  end

  def latest_event_change_json
    changes = order.event.event_changes
    change = if changes.loaded?
      changes.select { |candidate| EventChange::TYPES.include?(candidate.change_type) }
        .max_by { |candidate| [candidate.occurred_at || Time.at(0), candidate.id] }
    else
      changes.buyer_visible.order(occurred_at: :desc, id: :desc).first
    end
    return unless change

    responses = change.event_change_responses
    response = if responses.loaded?
      responses.find { |candidate| candidate.order_id == order.id }
    else
      responses.find_by(order: order)
    end
    # A recorded refund request keeps the window it was made in for the
    # tickets it named.
    eligibility = EventChangeRefundEligibility.for_recorded_request(order: order, change: change, response: response)
    {
      id: change.id,
      change_type: change.change_type,
      reason: change.reason,
      before: change.before_data,
      after: change.after_data,
      occurred_at: change.occurred_at,
      response: response&.decision,
      response_available: eligibility.order_predates_change,
      refund_eligible: eligibility.eligible?,
      refund_deadline_at: eligibility.eligible? ? eligibility.deadline_at : nil
    }
  end

  def order_item_json(item)
    description = if item.metadata.is_a?(Hash) && item.metadata["description"].present?
      item.metadata["description"]
    elsif !item.item_ticket?
      item.catalog_item&.description.presence
    end
    {
      id: item.id,
      name: item.name,
      description: description,
      tier_name: item.tier_name,
      item_kind: item.item_kind,
      fulfillment_status: item.catalog_fulfillment&.status,
      unit_price_cents: item.unit_price_cents,
      quantity: item.quantity,
      subtotal_cents: item.subtotal_cents,
      discount_cents: item.discount_cents,
      fee_cents: item.fee_cents,
      tax_cents: item.tax_cents,
      organizer_proceeds_cents: item.organizer_proceeds_cents
    }
  end

  def ticket_json(ticket)
    transferred_away = ticket.transferred_away_from?(order)
    json = {
      id: ticket.id,
      display_credential: transferred_away ? nil : ticket.display_credential,
      scan_credential: !transferred_away && ticket.admission_allowed? ? ticket.scan_credential : nil,
      status: transferred_away ? "transferred" : ticket.status,
      admission_allowed: !transferred_away && ticket.admission_allowed?,
      admission_block_reason: ticket_admission_block_reason(ticket),
      attendee_name: transferred_away ? nil : ticket.attendee_name,
      checked_in_at: ticket.checked_in_at,
      pending_transfer: !transferred_away && ticket.issued? ? ticket.pending_transfer_summary : nil,
      refundable_cents: !transferred_away && ticket.issued? ? ticket_refundable_amounts.fetch(ticket.id, 0) : 0,
      ticket_type: {
        id: ticket.ticket_type.id,
        name: ticket.ticket_type.name,
        price_cents: ticket.order_item&.unit_price_cents || ticket.ticket_type.price_cents
      },
      seat: seat_json(ticket)
    }

    if ticket.pass_parent?
      children = Passes::TicketPayload.sort_children(pass_children_by_parent_id.fetch(ticket.id, []))
      held_children = transferred_away ? [] : children.reject { |child| child.transferred_away_from?(order) }
      json.merge!(
        is_pass: true,
        pass_parent: true,
        pass_child: false,
        admissions_per_night: ticket.ticket_type.admissions_per_night,
        pass_nights_count: children.map(&:event_id).uniq.size,
        age_disclosure: transferred_away ? nil : AgeRestrictions::Presenter.for_pass_parent(
          ticket,
          children: held_children,
          order: order,
          policy_approval: @policy_approval
        ),
        child_tickets: children.map { |child|
          child_transferred = transferred_away || child.transferred_away_from?(order)
          Passes::TicketPayload.child_json(
            child,
            expose_credential: !child_transferred,
            transferred_away: child_transferred,
            policy_approval: @policy_approval
          )
        }
      )
    else
      json[:age_disclosure] = transferred_away ? nil : AgeRestrictions::Presenter.for_ticket(ticket, order: order, policy_approval: @policy_approval)
    end

    json
  end

  def ticket_admission_block_reason(ticket)
    return nil if ticket.cancelled? || (ticket.pass_child? && ticket.parent_ticket&.cancelled?)
    if ticket.inventory_retained? || (ticket.pass_child? && ticket.parent_ticket&.inventory_retained?)
      return "Refunded or disputed admission requires organizer review"
    end
    "Ticket access is paused while its refund is pending" if ticket.refund_pending?
  end

  def seat_json(ticket)
    return unless ticket.event_seat

    seat = ticket.event_seat
    venue_seat = seat.venue_seat
    {
      id: seat.id,
      display_label: seat.display_label,
      section: venue_seat.seating_row.seating_section.name,
      row: venue_seat.seating_row.label,
      seat: venue_seat.label,
      accessibility_kind: venue_seat.accessibility_kind,
      obstructed_view: venue_seat.obstructed_view,
      view_note: venue_seat.view_note
    }
  end

  def latest_payment
    payments = order.payments
    return payments.max_by(&:id) if payments.loaded?

    payments.order(:id).last
  end

  def payment_method_json
    payment = order.payments.to_a.select { |entry| entry.succeeded? || entry.partially_refunded? || entry.refunded? }.max_by(&:id)
    return unless payment

    # Only the card summary already saved by the provider is safe to expose.
    brand, last4 = payment.card_summary.values_at(:brand, :last4)
    { type: payment.provider, card_brand: brand, last4: last4 }.compact
  end

  def refund_history_json
    order.refunds.to_a.sort_by { |refund| [refund.created_at, refund.id] }.reverse.map do |refund|
      { id: refund.id, amount_cents: refund.amount_cents, status: refund.status,
        requested_at: refund.created_at, succeeded_at: refund.succeeded_at }
    end
  end

  def confirmation_delivery
    deliveries = order.message_deliveries
    if deliveries.loaded?
      relevant = deliveries.select(&:ticket_email?)
      delivery = relevant.max_by(&:id)
      unknown = relevant.any?(&:unconfirmed_provider_result?)
    else
      relevant = deliveries.ticket_email
      delivery = relevant.order(id: :desc).first
      unknown = relevant.unconfirmed_provider_result.exists?
    end
    return unless delivery

    # The status describes the latest email; reconciliation includes any older
    # confirmation/fulfillment attempt whose provider outcome is still unknown.
    { status: delivery.status, simulated: delivery.provider == "simulated", updated_at: delivery.updated_at,
      reconciliation_required: unknown }
  end

  def ordered_order_items
    items = order.order_items
    return items.sort_by(&:id) if items.loaded?

    items.order(:id).to_a
  end

  def presented_tickets
    @presented_tickets ||= begin
      tickets = order.tickets.to_a
      if tickets.any?
        ActiveRecord::Associations::Preloader.new(
          records: tickets,
          associations: [
            :event, :ticket_type, :order_item, :inventory_retention, :pending_refund_tickets, :ticket_transfers,
            { parent_ticket: [:pending_refund_tickets, :inventory_retention] },
            { event_seat: { venue_seat: { seating_row: :seating_section } } }
          ]
        ).call
      end
      tickets.sort_by(&:id)
    end
  end

  def pass_children_by_parent_id
    @pass_children_by_parent_id ||= presented_tickets.select(&:pass_child?).group_by(&:parent_ticket_id)
  end

  def top_level_tickets
    @top_level_tickets ||= begin
      parent_ids = presented_tickets.select(&:pass_parent?).map(&:id).to_set
      presented_tickets.reject { |ticket| ticket.pass_child? && parent_ids.include?(ticket.parent_ticket_id) }
    end
  end

  def ticket_refundable_amounts
    @ticket_refundable_amounts ||= presented_tickets.group_by(&:order_item).each_with_object({}) do |(item, tickets), amounts|
      next unless item

      ordered = tickets.sort_by(&:id)
      item_total = item.subtotal_cents + item.fee_cents + item.tax_cents - item.discount_cents
      allocations = Commerce::MoneyAllocator.call(item_total, Array.new(ordered.length, 1))
      ordered.each_with_index { |ticket, index| amounts[ticket.id] = allocations[index] }
    end
  end
end

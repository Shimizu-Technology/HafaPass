# frozen_string_literal: true

module OrganizerFees
  # Counts the paid cash box-office tickets an active agreement charges for.
  #
  # Counted: positive-priced ticket units on settled door-cash orders
  # (Commerce::OrganizerCustody, the same cash rule as the settlement
  # calculator), in-person or accepted offline cash, whose sale time falls in
  # the agreement's covered sales period. A late offline sync uses the sale
  # time the server validated against its cash pack, not the upload time.
  #
  # Not counted: card and phone sales, free/roster/comp/guest-list tickets and
  # add-ons; a voided sale or completed full cash return; and the exact ticket
  # units a completed ticket-selected refund returned.
  #
  # Fail closed: a completed cash return that names no tickets on an order it
  # did not fully return (an amount-only partial return) has no ticket-unit
  # evidence, so it is never guessed either way. It is a blocker until finance
  # records how many units it returned (OrganizerFeeUnitReconciliation, audited),
  # and so is an open offline cash pack (drawer not closed out). Return
  # evidence that adds up to more tickets than an order sold (finance's
  # decisions plus ticket-selected returns) conflicts, so it blocks too until
  # finance corrects a decision; it is never silently capped.
  class CashTicketCount
    SETTLED_STATUSES = %w[completed partially_refunded refunded].freeze

    OrderCount = Data.define(:order_id, :sold_at, :sold_units, :selected_units, :reconciled_units, :excluded_units,
      :units, :status, :offline)
    Result = Data.define(:units, :orders, :blockers, :amount_only_returns, :reconciled_returns, :open_pack_ids)

    def self.call(agreement)
      new(agreement).call
    end

    def initialize(agreement)
      @agreement = agreement
      @event = agreement.event
    end

    def call
      counts = cash_orders.map { |order| count_order(order) }
      blockers = []
      if amount_only_returns.any?
        blockers << "Reconcile #{amount_only_returns.size} partial cash #{"return".pluralize(amount_only_returns.size)} " \
          "recorded by amount only (no tickets selected) before issuing organizer fees"
      end
      over = counts.count { |order| order.status == "returns_exceed_sold" }
      if over.positive?
        blockers << "Correct the return decisions on #{over} cash #{"order".pluralize(over)} that return more " \
          "tickets than #{over == 1 ? "it" : "they"} sold before issuing organizer fees"
      end
      if open_pack_ids.any?
        blockers << "Close out #{open_pack_ids.size} open offline cash #{"drawer".pluralize(open_pack_ids.size)} " \
          "before issuing organizer fees"
      end
      Result.new(units: counts.sum(&:units), orders: counts, blockers: blockers,
        amount_only_returns: amount_only_returns, reconciled_returns: reconciled_returns, open_pack_ids: open_pack_ids)
    end

    private

    attr_reader :agreement, :event

    def orders
      @orders ||= event.orders.where(status: SETTLED_STATUSES).excluding_test_payments.order(:id).to_a
        .reject(&:never_fulfilled?)
    end

    def cash_orders
      @cash_orders ||= begin
        cash_ids = Commerce::OrganizerCustody.cash_order_ids(orders, orders.map(&:id))
        orders.select { |order| cash_ids.include?(order.id) }
      end
    end

    def items_by_order
      @items_by_order ||= OrderItem.where(order_id: cash_orders.map(&:id)).order(:id).to_a.group_by(&:order_id)
    end

    def refunds_by_order
      @refunds_by_order ||= Refund.succeeded.where(order_id: cash_orders.map(&:id)).on_sale.order(:id).to_a
        .group_by(&:order_id)
    end

    # Active ticket selections on completed refunds, by refund.
    def selections_by_refund
      @selections_by_refund ||= RefundTicket.active
        .where(refund_id: refunds_by_order.values.flatten.map(&:id))
        .includes(:ticket).order(:id).to_a.group_by(&:refund_id)
    end

    # Finance's current decision per refund: the one no later decision
    # replaced.
    def reconciliations_by_refund
      @reconciliations_by_refund ||= begin
        all = agreement.organizer_fee_unit_reconciliations.order(:id).to_a
        replaced = all.filter_map(&:supersedes_id).to_set
        all.reject { |reconciliation| replaced.include?(reconciliation.id) }.index_by(&:refund_id)
      end
    end

    def open_pack_ids
      @open_pack_ids ||= OfflineCashPack.open.where(event_id: event.id).order(:id).pluck(:id)
    end

    def amount_only_returns
      @amount_only_returns ||= partial_amount_returns.reject { |item| reconciliations_by_refund.key?(item[:refund_id]) }
    end

    # Amount-only returns finance already reconciled, with the current
    # decision, so a wrong count can be corrected.
    def reconciled_returns
      @reconciled_returns ||= partial_amount_returns.filter_map do |item|
        reconciliation = reconciliations_by_refund[item[:refund_id]]
        reconciliation && item.merge(reconciliation_id: reconciliation.id, excluded_units: reconciliation.excluded_units)
      end
    end

    # Partial cash returns that name no tickets, on covered orders with paid
    # ticket units. An order with none (an add-on-only cash sale) has nothing
    # to count, so its returns need no decision.
    def partial_amount_returns
      @partial_amount_returns ||= cash_orders.flat_map do |order|
        refunds = refunds_by_order.fetch(order.id, [])
        next [] if refunds.empty? || full_return?(order, refunds) || !agreement.covers?(sold_at(order))
        next [] unless items_by_order.fetch(order.id, []).any? { |item| paid_ticket_item?(item) }

        refunds.reject { |refund| selections_by_refund.key?(refund.id) }.map do |refund|
          { order_id: order.id, refund_id: refund.id, amount_cents: refund.amount_cents,
            returned_at: refund.succeeded_at }
        end
      end
    end

    def full_return?(order, refunds)
      order.refunded? || refunds.sum(&:amount_cents) >= order.total_cents
    end

    # The server-validated sale time: the offline sale time accepted against
    # its pack (Commerce::OfflineCash::SyncSale), else completion.
    def sold_at(order)
      offline = order.offline_cash_details.to_h["occurred_at"]
      offline.present? ? Time.iso8601(offline) : (order.completed_at || order.created_at)
    rescue ArgumentError
      order.completed_at || order.created_at
    end

    def paid_ticket_item?(item)
      item.item_ticket? && item.quantity.positive? && item.unit_price_cents.positive? &&
        (item.subtotal_cents - item.discount_cents).positive?
    end

    def count_order(order)
      time = sold_at(order)
      offline = order.offline_cash_details.present?
      eligible = items_by_order.fetch(order.id, []).select { |item| paid_ticket_item?(item) }
      sold = eligible.sum(&:quantity)
      return order_count(order, time, sold, sold, "outside_covered_period", offline) unless agreement.covers?(time)

      refunds = refunds_by_order.fetch(order.id, [])
      if refunds.any? && full_return?(order, refunds)
        voided = refunds.any? { |refund| refund.reason == Commerce::BoxOfficeSaleVoid::REASON }
        return order_count(order, time, sold, sold, voided ? "voided" : "fully_returned", offline)
      end

      selected = selected_units(refunds, eligible)
      reconciled = reconciled_units(refunds)
      unresolved = sold.positive? && refunds.any? do |refund|
        !selections_by_refund.key?(refund.id) && !reconciliations_by_refund.key?(refund.id)
      end
      status = if unresolved
        "amount_only_return"
      elsif selected + reconciled > sold
        "returns_exceed_sold"
      elsif (selected + reconciled).positive?
        "partly_returned"
      else
        "counted"
      end
      order_count(order, time, sold, [selected + reconciled, sold].min, status, offline,
        selected: selected, reconciled: reconciled)
    end

    # Exact ticket units the completed ticket-selected refunds returned, per
    # eligible line, never more than the line sold. Pass child tickets are not
    # separate units.
    def selected_units(refunds, eligible)
      by_item = Hash.new { |hash, key| hash[key] = Set.new }
      refunds.each do |refund|
        selections_by_refund.fetch(refund.id, []).each do |selection|
          ticket = selection.ticket
          next if ticket.nil? || ticket.parent_ticket_id.present?

          by_item[ticket.order_item_id] << ticket.id
        end
      end
      eligible.sum { |item| [by_item[item.id].size, item.quantity].min }
    end

    # Units finance recorded for amount-only returns.
    def reconciled_units(refunds)
      refunds.sum do |refund|
        next 0 if selections_by_refund.key?(refund.id)

        reconciliations_by_refund[refund.id]&.excluded_units.to_i
      end
    end

    # excluded_units is capped at what the order sold; selected_units and
    # reconciled_units are the uncapped evidence behind it.
    def order_count(order, time, sold, excluded, status, offline, selected: 0, reconciled: 0)
      OrderCount.new(order_id: order.id, sold_at: time, sold_units: sold, selected_units: selected,
        reconciled_units: reconciled, excluded_units: excluded, units: [sold - excluded, 0].max, status: status,
        offline: offline)
    end
  end
end

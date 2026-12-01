# frozen_string_literal: true

module Passes
  # Pro-rated pass refunds when one included night is cancelled.
  #
  # A pass ticket's share for a night is its price share (ticket price,
  # service fee and tax: Ticket#price_share_cents) divided by the number of
  # nights issued with the pass (its child tickets), rounded down to the cent.
  # The cancellation that leaves none of the pass's nights active takes the
  # remainder instead, so cancelling every night returns exactly the pass
  # price. A share is also capped by what the pass's earlier cancelled nights
  # have not already claimed, so the shares never add up to more than the
  # pass price, whichever order the nights are cancelled in. The buyer's fee
  # is refunded in the same proportion as the ticket price, as on any
  # cancellation refund (policies.yml: cancellation refunds include fees).
  #
  # The money moves through the cancelled night's EventCancellationRefundRun
  # as pass_night items: the same job, idempotency keys, retries, cash-return
  # recording, reconciliation queue and payout holds as the night's own orders.
  # Commerce::RefundCreator rechecks every share under the order and ticket
  # locks before reserving it.
  #
  # A series can turn the refunds off (EventSeries#pass_night_refunds_enabled):
  # the night still cancels and its child tickets are voided, without a refund.
  class NightRefunds
    REASON = "event_cancelled_pass_night"
    CASH_REASON = "event_cancelled_pass_night_cash_return"
    CARD_REASON = "event_cancelled_pass_night_manual_card_return"
    PAUSE_REASON = "An included night (%<night>s) was cancelled. Pass sales are paused so new buyers don't pay the full " \
      "price for fewer nights. Review the pass price, then resume sales."
    ACTIVE_ORDER_STATUSES = %w[completed partially_refunded].freeze

    class << self
      # Reserved (pending) or returned pro-rated refunds for one pass ticket.
      def returned_cents(order, ticket_id)
        refunds = order.refunds.loaded? ? order.refunds.select { |refund| refund.pending? || refund.succeeded? } :
          order.refunds.where(status: [:pending, :succeeded]).where("refunds.provider_payload ? 'pass_night'").to_a
        refunds.sum { |refund| refund.pass_night_shares.fetch(ticket_id, 0) }
      end

      # Whether cancelling a night refunds holders of passes sold on pass_event.
      # The setting belongs to the series that contains the pass event (or,
      # when the pass event is in no series, the series of the night). On
      # unless a series turned it off.
      def refunds_enabled?(pass_event, night)
        series = series_for(pass_event.id)
        series = series_for(night.id) if series.empty?
        series.all?(&:pass_night_refunds_enabled)
      end

      # One entry per pass order holding a pass that includes this night.
      # Before the cancellation commits (the preview) the night counts as
      # cancelled. run: the night's run, whose own items are not "earlier".
      def entries(night, run: nil)
        children = Ticket.where(event_id: night.id).where.not(parent_ticket_id: nil)
          .includes(parent_ticket: [:ticket_type, :order_item, :inventory_retention, :order,
            { child_tickets: :event }]).to_a
        parents = children.map(&:parent_ticket).compact.uniq(&:id).select { |parent| active_parent?(parent) }
        return [] if parents.empty?

        recorded = recorded_shares(parents.map(&:order_id).uniq, except_run: run)
        enabled = {}
        parents.group_by(&:order).sort_by { |order, _| order.id }.map do |order, order_parents|
          pass_event_id = order.event_id
          enabled[pass_event_id] = refunds_enabled?(order.event, night) unless enabled.key?(pass_event_id)
          shares = order_parents.sort_by(&:id).to_h do |parent|
            [parent.id, share_for(parent, night, prior_cents: recorded.fetch(parent.id, 0))]
          end
          { order: order, enabled: enabled.fetch(pass_event_id), shares: shares.select { |_id, cents| cents.positive? },
            ticket_count: order_parents.size }
        end
      end

      # Counts and totals for the organizer's cancel preview. Before the run
      # exists they are the shares the cancellation would refund; afterwards,
      # what is still to resolve on the run's pass items.
      def preview(night)
        paused = pass_ticket_types(night).map do |ticket_type|
          { id: ticket_type.id, name: ticket_type.name, event_id: ticket_type.event_id, event_title: ticket_type.event.title,
            sales_paused: ticket_type.sales_paused? }
        end
        empty = { holder_count: 0, ticket_count: 0, total_cents: 0, cash_count: 0, withheld_holder_count: 0,
          withheld_ticket_count: 0, free_holder_count: 0, refunds_enabled: true, ticket_types: paused }
        return empty if paused.empty?

        run = night.event_cancellation_refund_run
        return run_preview(run, empty) if run

        entries = entries(night)
        balances = EventCancellationRefunds.order_balances(entries.map { |entry| [entry[:order].id, entry[:order].payment_method] })
          .index_by { |balance| balance[:order_id] }
        refundable = []
        withheld = []
        free = []
        entries.each do |entry|
          amount = [entry[:shares].values.sum, balances[entry[:order].id]&.fetch(:amount_cents) || 0].min
          if amount.zero?
            free << entry if entry[:order].total_cents.zero?
          elsif entry[:enabled]
            refundable << entry.merge(amount_cents: amount)
          else
            withheld << entry
          end
        end
        empty.merge(
          holder_count: refundable.size,
          ticket_count: refundable.sum { |entry| entry[:shares].size },
          total_cents: refundable.sum { |entry| entry[:amount_cents] },
          cash_count: refundable.count { |entry| entry[:order].payment_method == "door_cash" },
          withheld_holder_count: withheld.size,
          withheld_ticket_count: withheld.sum { |entry| entry[:shares].size },
          free_holder_count: free.size,
          refunds_enabled: withheld.empty? && entries.all? { |entry| entry[:enabled] }
        )
      end

      # Inside EventLifecycle's cancel: organization (FOR UPDATE) -> night
      # (FOR UPDATE) -> pass orders -> child tickets are already held, and the
      # night's child tickets are already cancelled. Takes the pass orders
      # (sorted by ID), the pass events' open payouts, then the pass ticket
      # types (sorted by ID) for the sales pause.
      def prepare!(event:, run:, actor:)
        entries = entries(event, run: run)
        Order.where(id: entries.map { |entry| entry[:order].id }).order(:id).lock.load if entries.any?
        balances = EventCancellationRefunds.order_balances(entries.map { |entry| [entry[:order].id, entry[:order].payment_method] })
          .index_by { |balance| balance[:order_id] }
        withheld = []
        created = []
        entries.each do |entry|
          next if entry[:shares].empty?
          next withheld << entry unless entry[:enabled]

          # Production leaves out test-mode payments (EventCancellationRefunds.order_balances).
          next unless (balance = balances[entry[:order].id])

          amount = [entry[:shares].values.sum, balance[:amount_cents]].min
          status = if balance[:open_dispute]
            :waiting_on_dispute
          elsif balance[:pending_refund]
            :waiting_on_pending_refund
          elsif amount.zero?
            :skipped
          elsif entry[:order].payment_method == "door_cash"
            :needs_manual
          else
            :pending
          end
          created << run.items.find_or_create_by!(order_id: entry[:order].id) do |item|
            item.kind = :pass_night
            item.pass_ticket_shares = entry[:shares].transform_keys(&:to_s)
            item.amount_cents = amount
            item.status = status
            item.last_error = case status
            when :waiting_on_dispute then "Waiting for dispute resolution"
            when :waiting_on_pending_refund then "Waiting for an existing refund"
            when :skipped then balance[:captured_cents].zero? ? "No payment to refund" : "Order already fully refunded"
            when :needs_manual then "Return this pass holder's share in cash, then record the return"
            end
          end
        end
        created.map { |item| item.order.event }.uniq(&:id).sort_by(&:id).each do |pass_event|
          EventCancellationRefunds.hold_payouts!(pass_event, actor: actor)
        end
        pause_pass_sales!(event, actor: actor)
        return if entries.empty?

        AuditLogger.record!(action: "event.pass_night_refunds_prepared", auditable: event, actor: actor,
          organization: event.organization,
          metadata: { run_id: run.id, holder_count: created.size, total_cents: created.sum(&:amount_cents),
            withheld_holder_count: withheld.size, withheld_ticket_count: withheld.sum { |entry| entry[:shares].size } })
      end

      # What a pass_night item still owes, under the organization and order
      # locks: each ticket's share less what this item already reserved or
      # returned, skipping passes refunded or cancelled since, capped by the
      # ticket's and the order's remaining balance.
      def refund_plan(item)
        order = item.order
        returned = Hash.new(0)
        order.refunds.where(status: [:pending, :succeeded]).where("refunds.idempotency_key LIKE ?",
          "#{ActiveRecord::Base.sanitize_sql_like(item.refund_key_prefix)}%").find_each do |refund|
          refund.pass_night_shares.each { |ticket_id, cents| returned[ticket_id] += cents }
        end
        targets = item.pass_ticket_shares.to_h.transform_keys(&:to_i)
        parents = order.tickets.where(id: targets.keys).includes(:ticket_type, :order_item, :inventory_retention,
          child_tickets: :event).index_by(&:id)
        shares = {}
        targets.sort.each do |ticket_id, cents|
          parent = parents[ticket_id]
          left = cents - returned[ticket_id]
          next unless left.positive? && parent && active_parent?(parent)

          left = [left, parent.refundable_cents].min
          shares[ticket_id] = left if left.positive?
        end
        total = shares.values.sum
        amount = [total, EventCancellationRefunds.balance_cents(order)].min
        if amount.positive? && amount < total
          shares = shares.keys.zip(Commerce::MoneyAllocator.call(amount, shares.values)).to_h.select { |_id, cents| cents.positive? }
        end
        return { amount_cents: 0, pass_night: nil } unless amount.positive?

        final = shares.keys.all? { |ticket_id| parents.fetch(ticket_id).child_tickets.all? { |child| child.event.cancelled_for_pass? } }
        { amount_cents: amount,
          pass_night: { event_id: item.event_cancellation_refund_run.event_id, shares: shares, final: final } }
      end

      # The pass ticket types that include this night, in ID order.
      def pass_ticket_types(night)
        TicketType.where(id: TicketTypeIncludedEvent.where(included_event_id: night.id).select(:ticket_type_id))
          .includes(:event).order(:id).to_a
      end

      # Called with the cancellation's locks (rank 1 and the night's rank 2);
      # ticket types are rank 5.
      def pause_pass_sales!(night, actor:)
        reason = format(PAUSE_REASON, night: night.title.to_s.truncate(120))
        TicketType.where(id: pass_ticket_types(night).map(&:id)).order(:id).lock.each do |ticket_type|
          next if ticket_type.sales_paused?

          ticket_type.update!(sales_paused_at: Time.current, sales_pause_reason: reason)
          AuditLogger.record!(action: "ticket_type.pass_sales_paused", auditable: ticket_type, actor: actor,
            organization: night.organization, event: ticket_type.event,
            after_data: { sales_paused_at: ticket_type.sales_paused_at.iso8601(6), sales_pause_reason: reason },
            metadata: { ticket_type_id: ticket_type.id, cancelled_event_id: night.id })
        end
      end

      def active_parent?(parent)
        !parent.cancelled? && !parent.inventory_retained? && ACTIVE_ORDER_STATUSES.include?(parent.order.status) &&
          !RefundTicket.active.where(ticket_id: parent.id).exists?
      end

      private

      def series_for(event_id)
        EventSeries.joins(:event_series_memberships).where(event_series_memberships: { event_id: event_id }).distinct.to_a
      end

      # Floor of price / nights, or the remainder when no other night is left.
      def share_for(parent, night, prior_cents:)
        price = parent.price_share_cents
        children = parent.child_tickets
        return 0 if price.zero? || children.empty?

        base = price / children.size
        final = children.all? { |child| child.event_id == night.id || child.event.cancelled_for_pass? }
        share = final ? price - (base * (children.size - 1)) : base
        [[share, price - prior_cents].min, 0].max
      end

      # Shares recorded for these orders' passes by earlier cancelled nights.
      def recorded_shares(order_ids, except_run:)
        items = EventCancellationRefundItem.kind_pass_night.where(order_id: order_ids)
        items = items.where.not(event_cancellation_refund_run_id: except_run.id) if except_run
        items.pluck(:pass_ticket_shares).each_with_object(Hash.new(0)) do |shares, totals|
          shares.each { |ticket_id, cents| totals[ticket_id.to_i] += cents.to_i }
        end
      end

      def run_preview(run, empty)
        items = run.items.kind_pass_night.includes(:order).to_a
        open = items.reject { |item| item.refunded? || item.skipped? }
          .map { |item| [item, EventCancellationRefunds.item_amount_cents(item)] }
          .select { |_item, amount| amount.positive? }
        empty.merge(holder_count: open.size, ticket_count: open.sum { |item, _| item.pass_ticket_shares.size },
          total_cents: open.sum { |_item, amount| amount },
          cash_count: open.count { |item, _| item.order.payment_method == "door_cash" })
      end
    end
  end
end

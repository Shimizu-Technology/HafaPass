# frozen_string_literal: true

module Passes
  # Pro-rated pass refunds when one included night is cancelled.
  #
  # A pass ticket's share for a night is its price share (ticket price,
  # service fee and tax: Ticket#price_share_cents) divided by the number of
  # nights the pass was bought with (Ticket#pass_night_event_ids, recorded at
  # issuance), rounded down to the cent. The cancellation that leaves none of
  # those nights active takes the remainder instead, so cancelling every night
  # returns exactly the pass price. A night added to the pass after purchase
  # is a bonus: cancelling it refunds nothing to earlier buyers. A share is
  # also capped by what the pass's earlier cancelled nights have not already
  # claimed, so the shares never add up to more than the pass price, whichever
  # order the nights are cancelled in. The buyer's fee is refunded in the same
  # proportion as the ticket price, as on any cancellation refund
  # (policies.yml: cancellation refunds include fees), from what the buyer
  # funded on the pass line (Commerce::LineLedger).
  #
  # The money moves through the cancelled night's EventCancellationRefundRun
  # as pass_night items (run.pass_items): the same job, idempotency keys,
  # retries, cash-return recording, reconciliation queue and payout holds as
  # the night's own orders. Commerce::RefundCreator rechecks every share, the
  # pass line's balance and any open dispute under the order and ticket locks
  # before reserving it.
  #
  # A series can turn the refunds off (EventSeries#pass_night_refunds_enabled):
  # the night still cancels and its child tickets are voided, without a refund.
  class NightRefunds
    REASON = "event_cancelled_pass_night"
    CASH_REASON = "event_cancelled_pass_night_cash_return"
    CARD_REASON = "event_cancelled_pass_night_manual_card_return"
    COVERED_MESSAGE = "Pass already refunded; this night's share is covered"
    PAUSE_REASON = "An included night (%<night>s) was cancelled. Pass sales are paused so new buyers don't pay the full " \
      "price for fewer nights. Review the pass price, then resume sales."
    # Shown instead of PAUSE_REASON to a member who cannot see every night
    # included in the pass, since PAUSE_REASON names the cancelled night.
    GENERIC_PAUSE_REASON = "An included night was cancelled. Pass sales are paused so new buyers don't pay the full " \
      "price for fewer nights. Review the pass price, then resume sales."
    ACTIVE_ORDER_STATUSES = %w[completed partially_refunded].freeze
    # The order's refunds come with it, so each pass's returned share
    # (Ticket#pass_night_returned_cents) is summed in memory.
    PARENT_INCLUDES = [:ticket_type, :order_item, :inventory_retention, { order: :refunds }, { child_tickets: :event }].freeze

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

      # The nights a pass was bought with (Ticket#pass_night_event_ids). A pass
      # without one (the previous release sold it during a rolling deploy)
      # falls back to the night tickets issued with it: those created no later
      # than its order's completion, since order completion issues the pass
      # and its nights before it marks the order completed, and a night added
      # later reaches the pass through sync_pass_holders afterwards. So a
      # bonus night never counts, whether or not sync recorded the basis.
      def basis_event_ids(parent)
        return parent.pass_night_event_ids if parent.pass_night_event_ids.present?

        children = parent.child_tickets.to_a
        completed_at = parent.order&.completed_at
        original = completed_at ? children.select { |child| child.created_at <= completed_at } : []
        (original.presence || children).map(&:event_id).uniq.sort
      end

      # :active, :refund_pending (a whole-pass refund is reserved but not yet
      # confirmed), or :closed (cancelled, refunded, reversed or the order is
      # no longer active).
      # refund_tickets: active RefundTickets by ticket ID (refund_tickets_for),
      # so callers with many passes look them up in one query.
      def parent_state(parent, refund_tickets = nil)
        return :closed if parent.cancelled? || parent.inventory_retained? || !ACTIVE_ORDER_STATUSES.include?(parent.order.status)

        refund_tickets ||= refund_tickets_for([parent])
        refund_ticket = refund_tickets[parent.id]
        return :active unless refund_ticket

        refund_ticket.refund.pending? ? :refund_pending : :closed
      end

      def active_parent?(parent, refund_tickets = nil)
        parent_state(parent, refund_tickets) == :active
      end

      def refund_tickets_for(parents)
        RefundTicket.active.includes(:refund).where(ticket_id: parents.map(&:id)).index_by(&:ticket_id)
      end

      # One entry per pass order holding a pass bought with this night. Before
      # the cancellation commits (the preview) the night counts as cancelled.
      # run: the night's run, whose own items are not "earlier". A pass whose
      # whole-pass refund is pending is kept: its share waits on that refund.
      def entries(night, run: nil, parents: nil)
        parents ||= Ticket.where(id: Ticket.where(event_id: night.id).where.not(parent_ticket_id: nil).select(:parent_ticket_id))
          .includes(*PARENT_INCLUDES).to_a
        refund_tickets = refund_tickets_for(parents)
        parents = parents.reject { |parent| parent_state(parent, refund_tickets) == :closed }
        return [] if parents.empty?

        recorded = recorded_shares(parents.map(&:order_id).uniq, except_run: run)
        events = Event.where(id: parents.flat_map { |parent| basis_event_ids(parent) }.uniq).index_by(&:id)
        enabled = {}
        parents.group_by(&:order).sort_by { |order, _| order.id }.map do |order, order_parents|
          pass_event_id = order.event_id
          enabled[pass_event_id] = refunds_enabled?(order.event, night) unless enabled.key?(pass_event_id)
          shares = order_parents.sort_by(&:id).to_h do |parent|
            [parent.id, share_for(parent, night, events, prior_cents: recorded.fetch(parent.id, 0))]
          end
          { order: order, enabled: enabled.fetch(pass_event_id), shares: shares.select { |_id, cents| cents.positive? },
            ticket_count: order_parents.size, parents: order_parents.index_by(&:id) }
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
        balances = balances_for(entries)
        refundable = []
        withheld = []
        free = []
        entries.each do |entry|
          amount = payable_cents(entry, balances[entry[:order].id]&.fetch(:amount_cents) || 0)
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
        created, withheld = create_items!(run, entries)
        hold_pass_payouts!(created, actor: actor)
        pause_pass_sales!(event, actor: actor)
        return if entries.empty?

        AuditLogger.record!(action: "event.pass_night_refunds_prepared", auditable: event, actor: actor,
          organization: event.organization,
          metadata: { run_id: run.id, holder_count: created.size, total_cents: created.sum(&:amount_cents),
            withheld_holder_count: withheld.size, withheld_ticket_count: withheld.sum { |entry| entry[:shares].size } })
      end

      # A pass held before a night was cancelled and paid for afterwards is
      # issued only its remaining nights (Passes::Issuance), but it was bought
      # with the cancelled one too. Called by order completion after issuing,
      # under its event (every included night), order and inventory locks: it
      # adds this order's share to each such night's run, as if the order had
      # been complete when the night was cancelled.
      def cover_missed_nights!(order, actor: nil)
        parents = order.tickets.where(parent_ticket_id: nil).includes(*PARENT_INCLUDES).select(&:pass_parent?)
        missed = parents.flat_map { |parent| basis_event_ids(parent) - parent.child_tickets.map(&:event_id) }.uniq.sort
        return [] if missed.empty?

        Event.where(id: missed).order(:id).filter_map do |night|
          run = night.event_cancellation_refund_run
          next unless run && night.cancelled_for_pass?

          entry = entries(night, run: run, parents: parents.select { |parent| basis_event_ids(parent).include?(night.id) })
            .find { |candidate| candidate[:order].id == order.id }
          next unless entry

          created, = create_items!(run, [entry])
          next if created.empty?

          hold_pass_payouts!(created, actor: actor || run.started_by)
          run.update!(status: :processing, completed_at: nil) unless run.processing?
          # Enqueued after commit (ApplicationJob.enqueue_after_transaction_commit).
          EventCancellationRefundJob.perform_later(run.id)
          created
        end.flatten
      end

      # What a pass_night item still owes, under the organization and order
      # locks: each ticket's share less what this item already reserved or
      # returned, skipping passes refunded or cancelled since, capped by the
      # ticket's remaining value, the pass line's remaining funded balance
      # and the order's remaining balance.
      def refund_plan(item)
        order = item.order
        returned = Hash.new(0)
        order.refunds.where(status: [:pending, :succeeded]).where("refunds.idempotency_key LIKE ?",
          "#{ActiveRecord::Base.sanitize_sql_like(item.refund_key_prefix)}%").find_each do |refund|
          refund.pass_night_shares.each { |ticket_id, cents| returned[ticket_id] += cents }
        end
        targets = item.pass_ticket_shares.to_h.transform_keys(&:to_i)
        parents = order.tickets.where(id: targets.keys).includes(*PARENT_INCLUDES).index_by(&:id)
        refund_tickets = refund_tickets_for(parents.values)
        shares = {}
        targets.sort.each do |ticket_id, cents|
          parent = parents[ticket_id]
          left = cents - returned[ticket_id]
          next unless left.positive? && parent && active_parent?(parent, refund_tickets)

          left = [left, parent.refundable_cents].min
          shares[ticket_id] = left if left.positive?
        end
        shares = cap_by_line(shares, parents)
        total = shares.values.sum
        amount = [total, EventCancellationRefunds.balance_cents(order)].min
        shares = scale(shares, amount) if amount.positive? && amount < total
        return { amount_cents: 0, pass_night: nil } unless amount.positive?

        events = Event.where(id: shares.keys.flat_map { |ticket_id| basis_event_ids(parents.fetch(ticket_id)) }.uniq).index_by(&:id)
        final = shares.keys.all? do |ticket_id|
          basis_event_ids(parents.fetch(ticket_id)).all? { |event_id| events[event_id]&.cancelled_for_pass? }
        end
        { amount_cents: amount,
          pass_night: { event_id: item.run.event_id, shares: shares, final: final } }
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

      # The organizer's Resume sales. Organization (FOR KEY SHARE, which the
      # audit insert's foreign key needs anyway) before the pass event and its
      # nights, so it never holds a night while waiting for a cancellation's
      # organization FOR UPDATE (docs/LOCKING.md). Returns false when the
      # ticket type was not paused.
      def resume_sales!(ticket_type:, actor:, request: nil)
        TicketType.transaction do
          ticket_type.event.organization.lock!("FOR KEY SHARE")
          Passes::Locking.lock_events!([ticket_type.event, *ticket_type.included_events.to_a])
          ticket_type.lock!
          next false unless ticket_type.sales_paused?

          before_data = { sales_paused_at: ticket_type.sales_paused_at.iso8601(6), sales_pause_reason: ticket_type.sales_pause_reason }
          ticket_type.update!(sales_paused_at: nil, sales_pause_reason: nil)
          AuditLogger.record!(action: "ticket_type.pass_sales_resumed", auditable: ticket_type, actor: actor,
            organization: ticket_type.event.organization, event: ticket_type.event, before_data: before_data,
            after_data: { sales_paused_at: nil, sales_pause_reason: nil },
            metadata: { ticket_type_id: ticket_type.id }, request: request)
          true
        end
      end

      private

      def series_for(event_id)
        EventSeries.joins(:event_series_memberships).where(event_series_memberships: { event_id: event_id }).distinct.to_a
      end

      def balances_for(entries)
        EventCancellationRefunds.order_balances(entries.map { |entry| [entry[:order].id, entry[:order].payment_method] })
          .index_by { |balance| balance[:order_id] }
      end

      # One pass_night item per entry with a share, in the night's run.
      # Returns [created items, entries withheld by the series opt-out].
      def create_items!(run, entries)
        balances = balances_for(entries)
        withheld = []
        created = []
        entries.each do |entry|
          next if entry[:shares].empty?
          next withheld << entry unless entry[:enabled]
          # Production leaves out test-mode payments (EventCancellationRefunds.order_balances).
          next unless (balance = balances[entry[:order].id])

          amount = payable_cents(entry, balance[:amount_cents])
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
          created << EventCancellationRefundItem.find_or_create_by!(pass_night_run_id: run.id, order_id: entry[:order].id) do |item|
            item.kind = :pass_night
            item.pass_ticket_shares = entry[:shares].transform_keys(&:to_s)
            item.amount_cents = amount
            item.status = status
            item.last_error = case status
            when :waiting_on_dispute then "Waiting for dispute resolution"
            when :waiting_on_pending_refund then "Waiting for an existing refund"
            when :skipped then balance[:captured_cents].zero? ? "No payment to refund" : COVERED_MESSAGE
            when :needs_manual then "Return this pass holder's share in cash, then record the return"
            end
          end
        end
        [created, withheld]
      end

      def hold_pass_payouts!(items, actor:)
        items.map { |item| item.order.event }.uniq(&:id).sort_by(&:id).each do |pass_event|
          EventCancellationRefunds.hold_payouts!(pass_event, actor: actor)
        end
      end

      # Floor of price / nights bought, or the remainder when no other of
      # those nights is left. Nothing for a night added after purchase.
      def share_for(parent, night, events, prior_cents:)
        basis = basis_event_ids(parent)
        price = parent.price_share_cents
        return 0 if price.zero? || !basis.include?(night.id)

        base = price / basis.size
        final = (basis - [night.id]).all? { |event_id| events[event_id]&.cancelled_for_pass? }
        share = final ? price - (base * (basis.size - 1)) : base
        [[share, price - prior_cents].min, 0].max
      end

      # What an entry's shares would refund now, capped as refund_plan caps
      # them: each pass ticket's remaining value, then its line's remaining
      # funded balance, then the order's balance. The item keeps the uncapped
      # shares as its target.
      def payable_cents(entry, balance_cents)
        parents = entry.fetch(:parents)
        capped = entry[:shares].to_h { |ticket_id, cents| [ticket_id, [cents, parents.fetch(ticket_id).refundable_cents].min] }
        [cap_by_line(capped.select { |_id, cents| cents.positive? }, parents).values.sum, balance_cents].min
      end

      # The shares on one pass line never exceed what the buyer funded on it
      # and has not had back (Commerce::LineLedger), so Stripe is never sent
      # an amount the ledger cannot record.
      def cap_by_line(shares, parents)
        shares.keys.group_by { |ticket_id| parents.fetch(ticket_id).order_item }.each_with_object({}) do |(line, ids), capped|
          line_shares = ids.to_h { |ticket_id| [ticket_id, shares.fetch(ticket_id)] }
          capacity = line ? Commerce::LineLedger.capacity(line) : 0
          capped.merge!(line_shares.values.sum > capacity ? scale(line_shares, capacity) : line_shares)
        end.select { |_ticket_id, cents| cents.positive? }
      end

      def scale(shares, amount)
        shares.keys.zip(Commerce::BoundedAllocator.call(amount, shares.values)).to_h.select { |_ticket_id, cents| cents.positive? }
      end

      # Shares recorded for these orders' passes by other cancelled nights.
      def recorded_shares(order_ids, except_run:)
        items = EventCancellationRefundItem.kind_pass_night.where(order_id: order_ids)
        items = items.where.not(pass_night_run_id: except_run.id) if except_run
        items.pluck(:pass_ticket_shares).each_with_object(Hash.new(0)) do |shares, totals|
          shares.each { |ticket_id, cents| totals[ticket_id.to_i] += cents.to_i }
        end
      end

      def run_preview(run, empty)
        items = run.pass_items.includes(:order).to_a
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

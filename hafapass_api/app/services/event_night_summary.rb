# frozen_string_literal: true

# One-screen closeout for an event night: tickets by sales channel and ticket
# type, door cash expected by seller and location, check-ins, refunds and
# voids, and where the money is.
#
# Money is never recalculated here. Channel amounts use the drawer report's
# definitions (order total, succeeded on-sale refunds) over the settlement
# calculator's order scope; the drawer and payout lines are the drawer
# report's and payout statement's own figures, read in one snapshot.
# `reconciles` checks the channels against both to the cent; a spec holds it.
#
# `amounts:` (view_finance) adds money; `counts:` (view_attendees) adds
# check-ins. Sale quantities are shown with either, as the payout statement
# already shows them to finance.
class EventNightSummary
  SETTLED_STATUSES = %i[completed partially_refunded refunded].freeze
  CHANNELS = %w[online door_card door_cash comps].freeze
  CSV_HEADER = %w[section line count amount note].freeze

  def self.call(**)
    new(**).call
  end

  def initialize(event:, amounts:, counts:)
    @event = event
    @amounts = amounts
    @counts = counts
  end

  def call
    @call ||= with_consistent_snapshot do
      data = {
        event: event_json,
        generated_at: Time.current,
        currency: event.organization.currency.upcase,
        includes_amounts: amounts,
        includes_counts: counts,
        channels: channels,
        channel_totals: channel_totals,
        ticket_types: ticket_types,
        refunds: refunds
      }
      data[:check_ins] = check_ins if counts
      if amounts
        data[:drawer] = drawer
        data[:payout] = payout
        data[:reconciliation] = reconciliation
        data[:reconciles] = data[:reconciliation].values.all? { |check| check[:matches] }
      end
      data
    end
  end

  # Spreadsheet rows: section, line, count, amount (dollars), note.
  def csv_rows
    data = call
    money = ->(cents) { cents.nil? ? nil : FinanceExports.money(cents) }
    rows = [
      ["Summary", "Event", nil, nil, event.title],
      ["Summary", "Generated", nil, nil, data[:generated_at].in_time_zone(event.event_time_zone).iso8601]
    ]
    data[:channels].each do |row|
      rows << ["Tickets by channel", CHANNEL_LABELS.fetch(row[:key]), row[:tickets_count], money.(row[:net_cents]),
        amounts ? "#{row[:orders_count]} orders · gross #{money.(row[:gross_cents])} · refunded #{money.(row[:refunded_cents])}" : "#{row[:orders_count]} orders"]
    end
    totals = data[:channel_totals]
    rows << ["Tickets by channel", "Total", totals[:tickets_count], money.(totals[:net_cents]), "#{totals[:orders_count]} orders"]
    data[:ticket_types].each do |row|
      rows << ["Tickets by type", row[:name], row[:active_count], money.(row[:gross_cents]),
        "#{row[:sold_count]} sold#{row[:free] ? ' · $0 ticket' : ''}#{row[:pass] ? ' · pass' : ''}"]
    end
    if data[:drawer]
      data[:drawer][:by_seller].each do |row|
        rows << ["Cash expected by seller", row[:seller_name], row[:cash_orders_count], money.(row[:cash_cents]), nil]
      end
      data[:drawer][:by_location].each do |row|
        rows << ["Cash expected by location", row[:location], row[:cash_orders_count], money.(row[:cash_cents]), nil]
      end
    end
    if data[:check_ins]
      CHECK_IN_LABELS.each { |key, label| rows << ["Check-ins", label, data[:check_ins][key], nil, nil] }
    end
    refunds = data[:refunds]
    rows << ["Refunds and voids", "Refunds", refunds[:refunds_count], money.(refunds[:refunded_cents]), nil]
    rows << ["Refunds and voids", "Undone door sales", refunds[:voids_count], money.(refunds[:voided_cents]), nil]
    if data[:payout]
      PAYOUT_LABELS.each { |key, label| rows << ["Payout", label, nil, money.(data[:payout][key]), nil] }
      rows << ["Payout", "Status", nil, nil, data[:payout][:status_label]]
      rows << ["Payout", "Reconciles with drawer report and payout statement", nil, nil, data[:reconciles] ? "Yes" : "No"]
    end
    rows
  end

  CHANNEL_LABELS = {
    "online" => "Online card",
    "door_card" => "Door card (terminal, link or keyed)",
    "door_cash" => "Door cash",
    "comps" => "Comps and guest list"
  }.freeze
  CHECK_IN_LABELS = {
    admitted_count: "Admitted",
    door_sold_admitted_count: "Door-sold tickets admitted",
    online_admitted_count: "Online tickets scanned",
    guest_list_admitted_count: "Guest list admitted",
    re_entry_count: "Re-entries"
  }.freeze
  PAYOUT_LABELS = {
    door_cash_cents: "Door cash you already hold",
    net_proceeds_cents: "Card money HåfaPass holds for you",
    transferred_cents: "Already sent to you",
    in_progress_cents: "On the way",
    reserve_held_cents: "Chargeback reserve held",
    still_to_come_cents: "Still to come"
  }.freeze

  private

  attr_reader :event, :amounts, :counts

  def with_consistent_snapshot
    if ActiveRecord::Base.connection.open_transactions.zero?
      ActiveRecord::Base.transaction(isolation: :repeatable_read) do
        ActiveRecord::Base.connection.execute("SET TRANSACTION READ ONLY")
        yield
      end
    else
      yield
    end
  end

  def event_json
    {
      id: event.id,
      title: event.title,
      slug: event.slug,
      starts_at: event.starts_at,
      ends_at: event.ends_at,
      timezone: event.event_time_zone.tzinfo.name,
      venue_name: event.venue_name
    }
  end

  # The settlement calculator's sales: settled, real-money, fulfilled orders.
  def orders
    @orders ||= event.orders.where(status: SETTLED_STATUSES).excluding_test_payments
      .includes(:payments, :order_items, tickets: :order_item).order(:id).to_a.reject(&:never_fulfilled?)
  end

  def refunds_by_order
    @refunds_by_order ||= Refund.succeeded.where(order_id: orders.map(&:id)).on_sale.order(:id).to_a.group_by(&:order_id)
  end

  # Same cash test as Commerce::DrawerReport and Settlements::Calculator.
  def channel_for(order)
    if order.source == "box_office"
      cash = order.payment_method == "door_cash" || order.payments.any? { |payment| payment.provider == "door_cash" }
      cash ? "door_cash" : "door_card"
    elsif order.source == "guest_list"
      "comps"
    else
      "online"
    end
  end

  def active_tickets(order)
    order.tickets.select { |ticket| ticket.parent_ticket_id.nil? && !ticket.cancelled? }
  end

  def channels
    @channels ||= begin
      grouped = orders.group_by { |order| channel_for(order) }
      CHANNELS.map do |key|
        group = grouped.fetch(key, [])
        row = { key: key, orders_count: group.size, tickets_count: group.sum { |order| active_tickets(order).size } }
        if amounts
          gross = group.sum(&:total_cents)
          refunded = group.sum { |order| refunds_by_order.fetch(order.id, []).sum(&:amount_cents) }
          row.merge!(gross_cents: gross, refunded_cents: refunded, net_cents: gross - refunded)
        end
        row
      end
    end
  end

  def channel_totals
    keys = %i[orders_count tickets_count] + (amounts ? %i[gross_cents refunded_cents net_cents] : [])
    keys.index_with { |key| channels.sum { |row| row[key] } }
  end

  # Ticket lines grouped like the payout statement (name — tier). Quantities
  # sold include later refunds; active excludes cancelled tickets.
  def ticket_types
    statement_rows = amounts ? statement[:sales_by_ticket].index_by { |row| row[:name] } : {}
    items = orders.flat_map(&:order_items).select(&:item_ticket?)
    ticket_type_ids = items.map(&:ticket_type_id).compact.uniq
    passes = TicketType.where(id: ticket_type_ids, is_pass: true).pluck(:id).to_set
    active = orders.flat_map { |order| active_tickets(order) }.group_by { |ticket| label(ticket.order_item) }
    items.group_by { |item| label(item) }.map do |name, group|
      row = {
        name: name,
        sold_count: group.sum(&:quantity),
        active_count: active.fetch(name, []).size,
        free: group.all? { |item| item.unit_price_cents.to_i.zero? },
        pass: group.any? { |item| passes.include?(item.ticket_type_id) }
      }
      row[:gross_cents] = statement_rows[name]&.fetch(:gross_cents, 0) || 0 if amounts
      row
    end.sort_by { |row| [-row[:sold_count], row[:name]] }
  end

  def label(order_item)
    return "Other" unless order_item

    [order_item.name, order_item.tier_name].compact_blank.uniq.join(" — ")
  end

  def check_ins
    admits = AdmissionAction.where(event_id: event.id, kind: :admit, result: :accepted)
    reversed = AdmissionAction.where(event_id: event.id, kind: :reverse, result: :accepted).select(:reverses_action_id)
    standing = admits.where.not(id: reversed)
    by_source = standing.where.not(reason_code: "re_entered").joins(ticket: :order)
      .group("orders.source").distinct.count(:ticket_id)
    door = by_source.fetch("box_office", 0)
    guest = by_source.fetch("guest_list", 0)
    total = by_source.values.sum
    {
      admitted_count: total,
      door_sold_admitted_count: door,
      online_admitted_count: total - door - guest,
      guest_list_admitted_count: guest,
      re_entry_count: standing.where(reason_code: "re_entered").count
    }
  end

  def refunds
    all = refunds_by_order.values.flatten
    voids = all.select { |refund| refund.reason == Commerce::BoxOfficeSaleVoid::REASON }
    row = {
      refunds_count: all.size - voids.size,
      voids_count: AuditLog.where(action: Commerce::BoxOfficeSaleVoid::AUDIT_ACTION, event_id: event.id).count
    }
    if amounts
      row[:refunded_cents] = (all - voids).sum(&:amount_cents)
      row[:voided_cents] = voids.sum(&:amount_cents)
    end
    row
  end

  def statement
    @statement ||= PayoutStatement.call(event: event)
  end

  def drawer
    breakdown = statement[:box_office_breakdown]
    { by_seller: breakdown[:by_seller], by_location: breakdown[:by_location], totals: breakdown[:totals] }
  end

  def payout
    totals = statement[:totals]
    {
      status: statement[:status],
      status_label: statement[:status_label],
      statement_reconciles: statement[:reconciles],
      **PAYOUT_LABELS.keys.index_with { |key| totals.fetch(key) }
    }
  end

  def reconciliation
    by_key = channels.index_by { |row| row[:key] }
    drawer_totals = statement[:box_office_breakdown][:totals]
    calculator = Settlements::Calculator.call(event).attributes
    {
      door_cash: check(by_key["door_cash"][:net_cents], drawer_totals[:cash_cents]),
      door_card: check(by_key["door_card"][:net_cents], drawer_totals[:card_cents]),
      door_cash_held: check(drawer_totals[:cash_proceeds_cents], statement[:totals][:door_cash_cents]),
      all_channels: check(channel_totals[:net_cents], calculator[:net_cents]),
      payout_statement: check(0, statement[:difference_cents])
    }
  end

  def check(summary_cents, source_cents)
    { summary_cents: summary_cents, source_cents: source_cents, matches: summary_cents == source_cents }
  end
end

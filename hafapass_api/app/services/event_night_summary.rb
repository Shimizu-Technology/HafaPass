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
  CHANNELS = %w[online online_free door_card door_cash comps].freeze
  # Admission eligibility for "valid" tickets, ignoring whether the event is
  # still published (a completed event's tickets were still valid that night).
  IGNORED_BLOCKS = %w[event_unavailable].freeze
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
      if counts
        data[:check_ins] = check_ins
        data[:id_checks] = id_checks
      end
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
    rows = [
      ["Summary", "Event", nil, nil, event.title],
      ["Summary", "Generated", nil, nil, data[:generated_at].in_time_zone(event.event_time_zone).iso8601]
    ]
    data[:channels].each do |row|
      rows << ["Tickets by channel", CHANNEL_LABELS.fetch(row[:key]), row[:tickets_count], money(row[:net_cents]),
        amounts ? "#{row[:orders_count]} orders · gross #{money(row[:gross_cents])} · refunded #{money(row[:refunded_cents])}" : "#{row[:orders_count]} orders"]
    end
    totals = data[:channel_totals]
    rows << ["Tickets by channel", "Total", totals[:tickets_count], money(totals[:net_cents]), "#{totals[:orders_count]} orders"]
    data[:ticket_types].each do |row|
      rows << ["Tickets by type", row[:name], row[:active_count], money(row[:gross_cents]),
        "#{row[:sold_count]} sold#{row[:free] ? ' · $0 ticket' : ''}#{row[:pass] ? ' · pass' : ''}"]
    end
    if data[:drawer]
      data[:drawer][:by_seller].each do |row|
        rows << ["Cash expected by seller", row[:seller_name], row[:cash_orders_count], money(row[:cash_cents]), nil]
      end
      data[:drawer][:by_location].each do |row|
        rows << ["Cash expected by location", row[:location], row[:cash_orders_count], money(row[:cash_cents]), nil]
      end
    end
    if data[:check_ins]
      CHECK_IN_LABELS.each { |key, label| rows << ["Check-ins", label, data[:check_ins][key], nil, nil] }
    end
    if data[:id_checks]
      ID_CHECK_LABELS.each { |key, label| rows << ["ID checks", label, data[:id_checks][:"#{key}_count"], nil, nil] }
    end
    refunds = data[:refunds]
    rows << ["Refunds and voids", "Refunds", refunds[:refunds_count], money(refunds[:refunded_cents]), nil]
    rows << ["Refunds and voids", "Undone door sales", refunds[:voids_count], money(refunds[:voided_cents]), nil]
    if data[:payout]
      PAYOUT_LABELS.each { |key, label| rows << ["Payout", label, nil, money(data[:payout][key]), nil] }
      rows << ["Payout", data[:payout][:still_to_come_label], nil, money(data[:payout][:still_to_come_cents]), nil]
      rows << ["Payout", "Status", nil, nil, data[:payout][:status_label]]
      rows << ["Payout", "Reconciles with drawer report and payout statement", nil, nil, data[:reconciles] ? "Yes" : "No"]
    end
    rows
  end

  CHANNEL_LABELS = {
    "online" => "Online card",
    "online_free" => "Online free",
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
  # Order matches the spec fixture report (passed, denied, not recorded, legacy).
  ID_CHECK_LABELS = {
    passed: "ID passed",
    denied: "ID denied",
    not_recorded: "ID not recorded",
    legacy: "ID confirmed (legacy scanner)"
  }.freeze
  # The payout statement's own labels, plus where the money physically is:
  # door cash and organizer-terminal card sales are already with the
  # organizer; HåfaPass holds only the custodial balance.
  PAYOUT_LABELS = {
    door_cash_cents: "Door cash you collected (already with you)",
    organizer_terminal_cents: "Card sales on your own terminal (already with you)",
    hafapass_holds_cents: "HåfaPass holds for you now",
    net_proceeds_cents: "Net proceeds",
    transferred_cents: "Sent to you",
    in_progress_cents: "On the way",
    reserve_held_cents: "Reserve held"
  }.freeze

  private

  attr_reader :event, :amounts, :counts

  def money(cents)
    cents.nil? ? nil : FinanceExports.money(cents)
  end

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
      .includes(:payments, :order_items, :disputes, :refunds,
        tickets: [:order_item, :inventory_retention, :pending_refund_tickets])
      .order(:id).to_a.reject(&:never_fulfilled?)
  end

  def refunds_by_order
    @refunds_by_order ||= Refund.succeeded.where(order_id: orders.map(&:id)).on_sale.order(:id).to_a.group_by(&:order_id)
  end

  # Same cash test as Commerce::DrawerReport and Settlements::Calculator.
  def channel_for(order)
    if order.source == "box_office"
      cash = order.payment_method == "door_cash" || order.payments.any? { |payment| payment.provider == "door_cash" }
      cash ? "door_cash" : "door_card"
    elsif Order::COMP_SOURCES.include?(order.source)
      "comps"
    else
      order.total_cents.zero? ? "online_free" : "online"
    end
  end

  def active_tickets(order)
    order.tickets.select { |ticket| ticket.parent_ticket_id.nil? && !ticket.cancelled? }.each do |ticket|
      ticket.association(:order).target = order
    end
  end

  # Could this ticket still get someone in? A refunded ticket kept after
  # admission, a pending refund or a disputed order does not count.
  def valid_ticket?(ticket)
    return false if ticket.cancelled?
    if ticket.pass_parent?
      return !(ticket.inventory_retained? || ticket.refund_pending? || ticket.order.ticket_access_blocked?)
    end

    reason = ticket.admission_block_reason(allow_checked_in: true)
    reason.nil? || IGNORED_BLOCKS.include?(reason)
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
    active = orders.flat_map { |order| active_tickets(order) }.select { |ticket| valid_ticket?(ticket) }
      .group_by { |ticket| label(ticket.order_item) }
    corrected_by_item = corrected_counts_by_order_item(items)
    items.group_by { |item| label(item) }.filter_map do |name, group|
      sold_count = group.sum { |item| [item.quantity - corrected_by_item.fetch(item.id, 0), 0].max }
      active_count = active.fetch(name, []).size
      next if sold_count.zero? && active_count.zero?

      row = {
        name: name,
        sold_count: sold_count,
        active_count: active_count,
        free: group.all? { |item| item.unit_price_cents.to_i.zero? },
        pass: group.any? { |item| passes.include?(item.ticket_type_id) }
      }
      row[:gross_cents] = statement_rows[name]&.fetch(:gross_cents, 0) || 0 if amounts
      row
    end.sort_by { |row| [-row[:sold_count], row[:name]] }
  end

  def corrected_counts_by_order_item(items)
    item_ids = items.map(&:id)
    return {} if item_ids.empty?

    SponsorCompCorrection.joins(:old_ticket)
      .where(tickets: { order_item_id: item_ids })
      .group("tickets.order_item_id")
      .count
  end

  def label(order_item)
    return "Other" unless order_item

    [order_item.name, order_item.tier_name].compact_blank.uniq.join(" — ")
  end

  # Admissions at this event, plus a pass event's own tickets admitted on its
  # included nights. First admissions include a scanner lead's admitting
  # override; reversed admissions are left out.
  def check_ins
    accepted = AdmissionAction.joins(ticket: :order)
      .where("admission_actions.event_id = :id OR orders.event_id = :id", id: event.id)
      .where(result: :accepted)
      .where.not(id: AdmissionAction.where(kind: :reverse, result: :accepted).where.not(reverses_action_id: nil)
        .select(:reverses_action_id))
    first = accepted.where(kind: :admit).where.not(reason_code: "re_entered")
      .or(accepted.where(kind: :override, reason_code: "lead_override_admitted"))
    by_source = first.group("orders.source").distinct.count(:ticket_id)
    door = by_source.fetch("box_office", 0)
    guest = by_source.slice(*Order::COMP_SOURCES).values.sum
    total = by_source.values.sum
    {
      admitted_count: total,
      door_sold_admitted_count: door,
      online_admitted_count: total - door - guest,
      guest_list_admitted_count: guest,
      re_entry_count: accepted.where(kind: :admit, reason_code: "re_entered").count
    }
  end

  # Door-lead ID accounting for the night summary. Count required ID checks
  # the scanner recorded, by outcome, across every service day on this event.
  # The pass-event scoping matches `check_ins` so admissions at included
  # nights roll up to the pass-selling event's summary too. A redundant
  # re-stamp on a quiet wristband re-entry — offline or online — collapses
  # into its earlier first check; a mid-day tightening to a stricter min age
  # stays visible because its evidence tuple differs. An unrecorded check has
  # no service day by constraint, so its occupancy day keeps separate days of
  # a multi-day event apart.
  ID_CHECK_KEY_COLUMNS = [:ticket_id, :credential_hash,
    Arel.sql("COALESCE(admission_actions.id_check_service_day, admission_actions.occupancy_day)"),
    :id_check_min_age, :id_check_outcome].freeze

  def id_checks
    accepted = AdmissionAction.joins(ticket: :order)
      .where("admission_actions.event_id = :id OR orders.event_id = :id", id: event.id)
      .where(result: :accepted).where.not(id_check_outcome: nil)
      .where.not(id: AdmissionAction.where(kind: :reverse, result: :accepted)
        .where.not(reverses_action_id: nil).select(:reverses_action_id))
    counted = accepted.where(kind: [AdmissionAction.kinds.fetch("admit"),
                                    AdmissionAction.kinds.fetch("id_denied")])
      .or(accepted.where(kind: AdmissionAction.kinds.fetch("override"),
            reason_code: "lead_override_admitted"))
    counts = Hash.new(0)
    counted.distinct.pluck(*ID_CHECK_KEY_COLUMNS).each { |row| counts[row.last] += 1 }
    {
      passed_count: counts["ok"],
      denied_count: counts["denied"],
      not_recorded_count: counts["id_check_not_recorded"],
      legacy_count: counts["legacy_verify"]
    }
  end

  # Undone sales come from the committed void audit and the refund it names,
  # never from a refund's reason text.
  def void_audits
    @void_audits ||= AuditLog.where(action: Commerce::BoxOfficeSaleVoid::AUDIT_ACTION, event_id: event.id).pluck(:metadata)
  end

  def refunds
    all = refunds_by_order.values.flatten
    void_refund_ids = void_audits.filter_map { |metadata| metadata.to_h["refund_id"]&.to_i }.to_set
    voids = all.select { |refund| void_refund_ids.include?(refund.id) }
    row = {
      refunds_count: all.size - voids.size,
      voids_count: void_audits.size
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

  def calculator
    @calculator ||= Settlements::Calculator.call(event)
  end

  def schedule
    @schedule ||= PayoutSchedule.for(event, result: calculator)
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
      door_cash_cents: totals[:door_cash_cents],
      organizer_terminal_cents: totals[:organizer_terminal_cents],
      # Custodial net proceeds (online and link card sales; the statement
      # already leaves out organizer custody) less what has been sent or is
      # on its way. Never negative here; "You owe" is the closing line.
      hafapass_holds_cents: [schedule.custodial_net_cents - totals[:transferred_cents] - totals[:in_progress_cents], 0].max,
      net_proceeds_cents: totals[:net_proceeds_cents],
      transferred_cents: totals[:transferred_cents],
      in_progress_cents: totals[:in_progress_cents],
      reserve_held_cents: totals[:reserve_held_cents],
      still_to_come_label: statement[:closing][:total_label],
      still_to_come_cents: statement[:closing][:total_cents]
    }
  end

  def reconciliation
    by_key = channels.index_by { |row| row[:key] }
    drawer_totals = statement[:box_office_breakdown][:totals]
    totals = calculator.attributes
    {
      door_cash: check(by_key["door_cash"][:net_cents], drawer_totals[:cash_cents]),
      door_card: check(by_key["door_card"][:net_cents], drawer_totals[:card_cents]),
      door_cash_held: check(drawer_totals[:cash_proceeds_cents], statement[:totals][:door_cash_cents]),
      terminal_card_held: check(schedule.organizer_direct_card_cents, statement[:totals][:organizer_terminal_cents]),
      all_channels: check(channel_totals[:net_cents], totals[:net_cents]),
      # The statement's full result: its lines add up and its words agree.
      payout_statement: { summary_cents: 0, source_cents: statement[:difference_cents],
        contradictions: statement[:contradictions], matches: statement[:reconciles] == true }
    }
  end

  def check(summary_cents, source_cents)
    { summary_cents: summary_cents, source_cents: source_cents, matches: summary_cents == source_cents }
  end
end

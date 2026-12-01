# frozen_string_literal: true

module Commerce
  # Box office drawer report grouped by seller and by sales location.
  # Uses the exact same settled-order, cash-custody and refund-item definitions
  # as Settlements::Calculator so totals reconcile to the cent with event
  # settlements and payout statements.
  class DrawerReport
    class InvalidFilter < StandardError; end

    SETTLED_STATUSES = [:completed, :partially_refunded, :refunded].freeze
    UNSPECIFIED_LOCATION = "Unspecified"
    UNASSIGNED_SELLER = "Unassigned"
    CSV_HEADER = %w[
      section seller location orders tickets cash_orders cash_gross cash_refunded cash_net
      card_orders card_gross card_refunded card_net total_gross total_refunded total_net
      organizer_proceeds currency
    ].freeze

    def self.call(**)
      new(**).call
    end

    def initialize(event:, from: nil, to: nil, seller_id: nil, location: nil, scope: "all")
      @event = event
      @from = parse_time(from, field: "from")
      @to = parse_time(to, field: "to")
      @seller_id = seller_id.present? ? Integer(seller_id, exception: false) : nil
      @location = location.to_s.strip.presence
      @scope = scope.to_s
      validate_filters!
    end

    def call
      rows = order_records
      by_seller = aggregate_groups(rows, key_fn: ->(entry) { [entry[:seller_id], entry[:seller_name]] }) do |(sid, sname), bucket|
        bucket.merge(seller_id: sid, seller_name: sname)
      end.sort_by { |row| [row[:seller_name].downcase, row[:seller_id].to_i] }

      by_location = aggregate_groups(rows, key_fn: ->(entry) { entry[:location] }) do |loc, bucket|
        bucket.merge(location: loc)
      end.sort_by { |row| row[:location].downcase }

      by_seller_and_location = aggregate_groups(rows, key_fn: ->(entry) { [entry[:seller_id], entry[:seller_name], entry[:location]] }) do |(sid, sname, loc), bucket|
        bucket.merge(seller_id: sid, seller_name: sname, location: loc)
      end.sort_by { |row| [row[:seller_name].downcase, row[:location].downcase, row[:seller_id].to_i] }

      totals = summarize(rows)

      {
        event_id: event.id,
        event_title: event.title,
        currency: event.organization.currency.upcase,
        timezone: event.event_time_zone.tzinfo.name,
        scope: scope,
        locations: event.effective_box_office_locations,
        filters: {
          from: from&.iso8601,
          to: to&.iso8601,
          seller_id: seller_id,
          location: location
        },
        totals: totals,
        by_seller: by_seller,
        by_location: by_location,
        by_seller_and_location: by_seller_and_location
      }
    end

    def csv_rows
      report = call
      currency = report[:currency]
      rows = []
      report[:by_seller].each do |row|
        rows << format_csv_row("By seller", row[:seller_name], nil, row, currency)
      end
      report[:by_location].each do |row|
        rows << format_csv_row("By location", nil, row[:location], row, currency)
      end
      report[:by_seller_and_location].each do |row|
        rows << format_csv_row("By seller and location", row[:seller_name], row[:location], row, currency)
      end
      rows << format_csv_row("Total", nil, nil, report[:totals], currency)
      rows
    end

    private

    attr_reader :event, :from, :to, :seller_id, :location, :scope

    def parse_time(value, field:)
      return nil if value.blank?
      return value if value.is_a?(Time) || value.is_a?(ActiveSupport::TimeWithZone)

      parsed = Time.zone.iso8601(value.to_s)
      raise InvalidFilter, "Invalid #{field} timestamp" unless parsed

      parsed
    rescue ArgumentError
      raise InvalidFilter, "Invalid #{field} timestamp"
    end

    def validate_filters!
      if from && to && from > to
        raise InvalidFilter, "Shift start time must be before end time"
      end
    end

    def base_orders
      relation = event.orders.where(source: "box_office", status: SETTLED_STATUSES).excluding_test_payments
      relation = relation.where(sold_by_id: seller_id) if seller_id
      if location
        if location.casecmp?(UNSPECIFIED_LOCATION)
          relation = relation.where(sales_location: [nil, ""])
        else
          relation = relation.where("LOWER(orders.sales_location) = ?", location.downcase)
        end
      end
      if from
        relation = relation.where("COALESCE(orders.completed_at, orders.created_at) >= ?", from)
      end
      if to
        relation = relation.where("COALESCE(orders.completed_at, orders.created_at) <= ?", to)
      end
      relation.includes(:sold_by, :order_items, :payments, :tickets, refunds: :refund_items).order(:id)
    end

    def order_records
      @order_records ||= base_orders.reject(&:never_fulfilled?).map { |order| extract_order(order) }
    end

    def extract_order(order)
      is_cash = order.payment_method == "door_cash" || order.payments.any? { |payment| payment.provider == "door_cash" }
      succeeded_refunds = order.refunds.select do |refund|
        refund.succeeded? &&
          (order.fulfilled_by_payment_id.nil? || refund.payment_id.nil? || refund.payment_id == order.fulfilled_by_payment_id)
      end
      refund_items = succeeded_refunds.flat_map(&:refund_items)
      gross_cents = order.total_cents
      refunded_cents = succeeded_refunds.sum(&:amount_cents)
      net_cents = gross_cents - refunded_cents
      proceeds_cents = order.order_items.sum(&:organizer_proceeds_cents) - refund_items.sum(&:organizer_proceeds_cents)

      tickets_count = if order.tickets.any?
        order.tickets.count { |ticket| ticket.parent_ticket_id.nil? && !ticket.cancelled? }
      else
        sold_qty = order.order_items.select(&:item_ticket?).sum(&:quantity)
        refunded_qty = refund_items.sum(&:quantity)
        [sold_qty - refunded_qty, 0].max
      end

      {
        seller_id: order.sold_by_id,
        seller_name: BoxOfficeReceipt.seller_display_name(order.sold_by) || UNASSIGNED_SELLER,
        location: order.sales_location.presence || UNSPECIFIED_LOCATION,
        is_cash: is_cash,
        tickets_count: tickets_count,
        gross_cents: gross_cents,
        refunded_cents: refunded_cents,
        net_cents: net_cents,
        proceeds_cents: proceeds_cents
      }
    end

    def aggregate_groups(entries, key_fn:)
      entries.group_by(&key_fn).map do |group_key, group_entries|
        yield group_key, summarize(group_entries)
      end
    end

    def summarize(entries)
      cash = entries.select { |entry| entry[:is_cash] }
      card = entries.reject { |entry| entry[:is_cash] }

      cash_gross = cash.sum { |entry| entry[:gross_cents] }
      cash_refunded = cash.sum { |entry| entry[:refunded_cents] }
      cash_net = cash_gross - cash_refunded

      card_gross = card.sum { |entry| entry[:gross_cents] }
      card_refunded = card.sum { |entry| entry[:refunded_cents] }
      card_net = card_gross - card_refunded

      {
        orders_count: entries.size,
        tickets_count: entries.sum { |entry| entry[:tickets_count] },
        cash_orders_count: cash.size,
        cash_gross_cents: cash_gross,
        cash_refunded_cents: cash_refunded,
        cash_cents: cash_net,
        card_orders_count: card.size,
        card_gross_cents: card_gross,
        card_refunded_cents: card_refunded,
        card_cents: card_net,
        total_gross_cents: cash_gross + card_gross,
        total_refunded_cents: cash_refunded + card_refunded,
        total_cents: cash_net + card_net,
        organizer_proceeds_cents: entries.sum { |entry| entry[:proceeds_cents] }
      }
    end

    def format_csv_row(section, seller, loc, data, currency)
      [
        section,
        seller,
        loc,
        data[:orders_count],
        data[:tickets_count],
        data[:cash_orders_count],
        FinanceExports.money(data[:cash_gross_cents]),
        FinanceExports.money(data[:cash_refunded_cents]),
        FinanceExports.money(data[:cash_cents]),
        data[:card_orders_count],
        FinanceExports.money(data[:card_gross_cents]),
        FinanceExports.money(data[:card_refunded_cents]),
        FinanceExports.money(data[:card_cents]),
        FinanceExports.money(data[:total_gross_cents]),
        FinanceExports.money(data[:total_refunded_cents]),
        FinanceExports.money(data[:total_cents]),
        FinanceExports.money(data[:organizer_proceeds_cents]),
        currency
      ]
    end
  end
end

# frozen_string_literal: true

module PartnerLinks
  # The organizer partner sales report and its CSV. Each fact is grouped on
  # its own grain (accepted daily landing, sale, ticket or pass root, scannable
  # credential, refund, dispute, commission entry) and only those per-partner
  # aggregates are joined, so a many-line sale with several refunds or
  # disputes never multiplies another fact.
  #
  # A sale is one ReferralAttribution whose order has fulfillment evidence:
  # completed_at (kept when a fulfilled order is later cancelled or refunded)
  # or a settled status on a legacy order without it. Pending, abandoned,
  # expired and never-fulfilled orders (classified, or legacy ones matched by
  # Commerce::NeverFulfilledCapture) are left out, as are Stripe test-mode
  # orders in production (Order.excluding_test_payments, like the other
  # finance reports). Free, cash and card sales stay. Distribution and fan
  # referral attribution never enter: only partner landings and partner
  # attributions are read.
  #
  # Refunds and disputes count only when the sale's own payment carries them
  # (hafapass_sale_owner_payment), outside the repayment fence, and with no
  # open never_fulfilled_sale_effects_held hold still waiting on ownership.
  class ReportService
    SETTLED_STATUSES = %w[completed partially_refunded refunded].freeze
    UNFULFILLED_STATUSES = %w[pending expired].freeze
    DISPUTE_BUCKETS = %w[open won lost late_win].freeze
    CAPTURED_STATUS_VALUES = Payment::CAPTURED_STATUSES.map { |status| Payment.statuses.fetch(status) }.freeze
    # An accepted admit that no accepted reversal undid, or a legacy check-in
    # recorded before admission actions existed.
    ACCEPTED_ACTION = AdmissionAction.results.fetch("accepted")
    ADMITTED_SQL = "tickets.status = #{Ticket.statuses.fetch('checked_in')} OR EXISTS (SELECT 1 FROM admission_actions admit " \
      "WHERE admit.ticket_id = tickets.id AND admit.kind = #{AdmissionAction.kinds.fetch('admit')} " \
      "AND admit.result = #{ACCEPTED_ACTION} AND NOT EXISTS (SELECT 1 FROM admission_actions undo " \
      "WHERE undo.reverses_action_id = admit.id AND undo.kind = #{AdmissionAction.kinds.fetch('reverse')} " \
      "AND undo.result = #{ACCEPTED_ACTION})) OR (tickets.first_admitted_at IS NOT NULL " \
      "AND NOT EXISTS (SELECT 1 FROM admission_actions earlier WHERE earlier.ticket_id = tickets.id))"
    ATTRIBUTION_JOIN = "INNER JOIN referral_attributions ON referral_attributions.order_id = %s"
    HELD_SQL = "NOT EXISTS (SELECT 1 FROM reconciliation_exceptions held WHERE held.order_id = %<table>s.order_id " \
      "AND held.code = '#{FinancialIntegrity::SALE_EFFECTS_HELD_CODE}' AND held.status = #{ReconciliationException.statuses.fetch('open')} " \
      "AND held.details->>'source_type' = '%<type>s' AND held.details->>'source_id' = %<table>s.id::text)"
    COMMISSION_BASE = "Earned on organizer proceeds from tickets and items (donations excluded), less refund and " \
      "dispute reversals and plus approved finance credits. Payouts are shown separately."

    CSV_WIDTH = 16 + (DISPUTE_BUCKETS.length * 2) + CommissionSummary::EMPTY.length
    CSV_DATED_COLUMNS = { visits: 5, sales: 6, gross: 7, refunds: 8, refunded: 9 }.freeze
    ROW_FIELDS = %i[visits sales gross_charged_cents refunds refunded_cents net_charged_cents units_sold units_returned net_units
      admission_credentials admitted].freeze

    # Production leaves Stripe test-mode money out (Order.excluding_test_payments).
    # Outside production test-mode sales and their effects stay, for QA.
    def self.live_only?
      Rails.env.production?
    end

    def self.sales(event)
      orders = Order.excluding_test_payments.where(event_id: event.id, never_fulfilled_at: nil).where.not(status: UNFULFILLED_STATUSES)
        .where("orders.completed_at IS NOT NULL OR orders.status IN (?)", SETTLED_STATUSES.map { |status| Order.statuses.fetch(status) })
        .where.not(Commerce::NeverFulfilledCapture.order_sql)
      ReferralAttribution.where(promoter_id: event.promoters.select(:id), order_id: orders.select(:id))
    end

    attr_reader :event, :zone, :calculated_at

    def initialize(event:, at: Time.current)
      @event = event
      @calculated_at = at
      @zone = event.event_time_zone
    end

    def as_json(*)
      report
    end

    def report
      @report ||= with_consistent_snapshot do
        rows = partners.map { |partner| partner_row(partner) }
        {
          event: { id: event.id, timezone: zone.tzinfo.identifier, currency: "usd" },
          calculated_at: calculated_at.in_time_zone(zone).iso8601,
          commission_base: COMMISSION_BASE,
          partners: rows,
          totals: totals(rows),
          visits_by_date: dated(visits_by_date, :visits),
          sales_by_completion_date: dated(sales_by_date, :sales, :gross_charged_cents),
          refunds_by_refund_date: dated(refunds_by_date, :refunds, :refunded_cents)
        }
      end
    end

    def csv
      # Build the report first so partners load inside its snapshot.
      data = report
      tz = zone.tzinfo.identifier
      header = ["Row", "Partner", "Code", "Category", "Date (#{tz})", "Visits", "Sales", "Gross charged", "Refunds", "Refunded",
        "Net charged", "Units sold", "Units refunded or cancelled", "Net units", "Admission credentials", "Admitted",
        *DISPUTE_BUCKETS.flat_map { |bucket| ["#{bucket.humanize} disputes", "#{bucket.humanize} dispute amount"] },
        "Commission earned", "Commission refund reversed", "Commission dispute reversed",
        "Commission credits (approved)", "Commission net reversed (refund + dispute - credits)",
        "Booked commission (earned less net reversed)", "Commission paid out (separate)",
        "Commission open review", "Calculated at (#{tz})"]
      names = partners.index_by(&:id)
      rows = data[:partners].map { |row| csv_total("Partner total", row, names[row[:partner_id]]) }
      rows << csv_total("All partners", data[:totals], nil)
      data[:visits_by_date].each { |row| rows << csv_dated("Visit date", row, names, visits: row[:visits]) }
      data[:sales_by_completion_date].each do |row|
        rows << csv_dated("Completion date", row, names, sales: row[:sales], gross: money(row[:gross_charged_cents]))
      end
      data[:refunds_by_refund_date].each do |row|
        rows << csv_dated("Refund date", row, names, refunds: row[:refunds], refunded: money(row[:refunded_cents]))
      end
      rows.each { |row| row << data[:calculated_at] }
      [header, rows]
    end

    private

    # Every fact reads one snapshot, so a sale completing mid-report cannot
    # show up in units but not in sales. Inside a caller's transaction the
    # report inherits that transaction's isolation.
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

    def partners
      @partners ||= event.promoters.order(:name, :id).to_a
    end

    def attributions
      @attributions ||= self.class.sales(event)
    end

    def partner_row(partner)
      id = partner.id
      visits = visits_by_date.select { |(promoter_id, _date), _| promoter_id == id }.sum { |_key, value| value[:visits] }
      sales = sales_by_date.select { |(promoter_id, _date), _| promoter_id == id }.values
      refunds = refunds_by_date.select { |(promoter_id, _date), _| promoter_id == id }.values
      units = unit_totals.fetch(id, [0, 0])
      credentials = admission_totals.fetch(id, [0, 0])
      gross = sales.sum { |value| value[:gross_charged_cents] }
      refunded = refunds.sum { |value| value[:refunded_cents] }
      {
        partner_id: id, name: partner.name, code: partner.code, category: partner.category, active: partner.active,
        commission_bps: partner.commission_bps, visits: visits, sales: sales.sum { |value| value[:sales] },
        gross_charged_cents: gross, refunds: refunds.sum { |value| value[:refunds] }, refunded_cents: refunded,
        net_charged_cents: gross - refunded, units_sold: units[0], units_returned: units[1], net_units: units[0] - units[1],
        admission_credentials: credentials[0], admitted: credentials[1],
        disputes: DISPUTE_BUCKETS.to_h { |bucket| [bucket.to_sym, dispute_totals.fetch([id, bucket], { count: 0, amount_cents: 0 })] },
        commission: commission.fetch(id, CommissionSummary::EMPTY).dup
      }
    end

    def totals(rows)
      ROW_FIELDS.to_h { |field| [field, rows.sum { |row| row[field] }] }.merge(
        disputes: DISPUTE_BUCKETS.to_h do |bucket|
          [bucket.to_sym, { count: rows.sum { |row| row[:disputes][bucket.to_sym][:count] },
            amount_cents: rows.sum { |row| row[:disputes][bucket.to_sym][:amount_cents] } }]
        end,
        commission: CommissionSummary::EMPTY.keys.to_h { |key| [key, rows.sum { |row| row[:commission][key] }] }
      )
    end

    # Accepted partner landings: one row per visitor per event-local day.
    def visits_by_date
      @visits_by_date ||= MarketplaceFunnelEvent.landing
        .where(event_id: event.id, promoter_id: partners.map(&:id)).where.not(event_local_date: nil)
        .group(:promoter_id, :event_local_date).distinct.count(:visitor_hash)
        .transform_values { |count| { visits: count } }
    end

    # One fulfilled sale per attribution, dated by completion in the event's zone.
    def sales_by_date
      @sales_by_date ||= begin
        date = local_date(completed_at_sql)
        attributions.joins(:order).group("referral_attributions.promoter_id", Arel.sql(date))
          .pluck("referral_attributions.promoter_id", Arel.sql(date), Arel.sql("COUNT(*)"), Arel.sql("COALESCE(SUM(orders.total_cents), 0)"))
          .to_h { |promoter_id, day, count, cents| [[promoter_id, day], { sales: count, gross_charged_cents: cents.to_i }] }
      end
    end

    # completed_at first. A legacy settled order without it is dated by its
    # recorded fulfilling payment, else its first capture, else its creation;
    # both payments must be in the report's payment mode.
    def completed_at_sql
      captured_at = "COALESCE(capture.succeeded_at, capture.created_at)"
      mode = self.class.live_only? ? " AND capture.id NOT IN (#{Payment.nonlive_stripe.select(:id).to_sql})" : ""
      "COALESCE(orders.completed_at, " \
        "(SELECT #{captured_at} FROM payments capture WHERE capture.id = orders.fulfilled_by_payment_id#{mode}), " \
        "(SELECT MIN(#{captured_at}) FROM payments capture WHERE capture.order_id = orders.id " \
        "AND capture.status IN (#{CAPTURED_STATUS_VALUES.join(', ')})#{mode}), orders.created_at)"
    end

    # A legacy order with captures in both modes can own one refund or
    # dispute per mode; production keeps only the live ones (and paymentless ones).
    def in_payment_mode(relation)
      return relation unless self.class.live_only?

      relation.where(payment_id: nil).or(relation.where.not(payment_id: Payment.nonlive_stripe.select(:id)))
    end

    # Succeeded refunds owned by the sale, each counted once on its own date.
    def refunds_by_date
      @refunds_by_date ||= begin
        date = local_date("COALESCE(refunds.succeeded_at, refunds.created_at)")
        sale_refunds.joins(format(ATTRIBUTION_JOIN, "refunds.order_id"))
          .group("referral_attributions.promoter_id", Arel.sql(date))
          .pluck("referral_attributions.promoter_id", Arel.sql(date), Arel.sql("COUNT(*)"), Arel.sql("SUM(refunds.amount_cents)"))
          .to_h { |promoter_id, day, count, cents| [[promoter_id, day], { refunds: count, refunded_cents: cents.to_i }] }
      end
    end

    # Ticket and pass roots: an admission child is never a purchased unit.
    def unit_totals
      @unit_totals ||= sale_tickets.where(parent_ticket_id: nil).group("referral_attributions.promoter_id")
        .pluck("referral_attributions.promoter_id", Arel.sql("COUNT(*)"), Arel.sql("COUNT(*) FILTER (WHERE #{returned_ticket_sql})"))
        .to_h { |promoter_id, sold, returned| [promoter_id, [sold, returned]] }
    end

    # Scannable credentials (direct tickets and pass night children).
    def admission_totals
      @admission_totals ||= sale_tickets.scannable.group("referral_attributions.promoter_id")
        .pluck("referral_attributions.promoter_id", Arel.sql("COUNT(*)"), Arel.sql("COUNT(*) FILTER (WHERE #{ADMITTED_SQL})"))
        .to_h { |promoter_id, credentials, admitted| [promoter_id, [credentials, admitted]] }
    end

    # Succeeded refunds the sale owns. A ticket is returned when it was
    # cancelled or one of these refunds selected it.
    def sale_refunds
      refunds = Refund.succeeded.on_sale.owned_by_sale.excluding_repayment_fenced
        .where(format(HELD_SQL, table: "refunds", type: "Refund")).where(order_id: attributions.select(:order_id))
      in_payment_mode(refunds)
    end

    def returned_ticket_sql
      @returned_ticket_sql ||= "tickets.status = #{Ticket.statuses.fetch('cancelled')} OR tickets.id IN " \
        "(#{RefundTicket.active.where(refund_id: sale_refunds.select(:id)).select(:ticket_id).to_sql})"
    end

    def sale_tickets
      Ticket.where(order_id: attributions.select(:order_id)).joins(format(ATTRIBUTION_JOIN, "tickets.order_id"))
    end

    # Disputes on the sale's own payment in the report's payment mode, outside
    # the repayment fence. Kept apart from buyer charge and refunds.
    def dispute_totals
      @dispute_totals ||= begin
        # A loss reversed by a late win stays lost with loss_reversed_at set.
        bucket = "CASE WHEN disputes.status = #{Dispute.statuses.fetch('open')} THEN 'open' " \
          "WHEN disputes.status = #{Dispute.statuses.fetch('won')} THEN 'won' " \
          "WHEN disputes.loss_reversed_at IS NOT NULL THEN 'late_win' ELSE 'lost' END"
        disputes = Dispute.on_sale.owned_by_sale.excluding_repayment_fenced
          .where(format(HELD_SQL, table: "disputes", type: "Dispute")).where(order_id: attributions.select(:order_id))
        in_payment_mode(disputes).joins(format(ATTRIBUTION_JOIN, "disputes.order_id"))
          .group("referral_attributions.promoter_id", Arel.sql(bucket))
          .pluck("referral_attributions.promoter_id", Arel.sql(bucket), Arel.sql("COUNT(*)"), Arel.sql("SUM(disputes.amount_cents)"))
          .to_h { |promoter_id, name, count, cents| [[promoter_id, name], { count: count, amount_cents: cents.to_i }] }
      end
    end

    def commission
      @commission ||= CommissionSummary.call(attributions)
    end

    def local_date(timestamp_sql)
      ActiveRecord::Base.sanitize_sql_array(["((#{timestamp_sql}) AT TIME ZONE 'UTC' AT TIME ZONE ?)::date", zone.tzinfo.identifier])
    end

    def dated(facts, *fields)
      facts.sort_by { |(promoter_id, date), _| [date, promoter_id] }.map do |(promoter_id, date), values|
        { partner_id: promoter_id, date: date.iso8601, **values.slice(*fields) }
      end
    end

    def csv_total(label, row, partner)
      [label, partner&.name || "", partner&.code || "", partner&.category || "", "", row[:visits], row[:sales],
        money(row[:gross_charged_cents]), row[:refunds], money(row[:refunded_cents]), money(row[:net_charged_cents]),
        row[:units_sold], row[:units_returned], row[:net_units], row[:admission_credentials], row[:admitted],
        *DISPUTE_BUCKETS.flat_map { |bucket| [row[:disputes][bucket.to_sym][:count], money(row[:disputes][bucket.to_sym][:amount_cents])] },
        *CommissionSummary::EMPTY.keys.map { |key| money(row[:commission][key]) }]
    end

    def csv_dated(label, row, names, **values)
      partner = names.fetch(row[:partner_id])
      line = Array.new(CSV_WIDTH, "")
      line[0, 5] = [label, partner.name, partner.code, partner.category || "", row[:date]]
      values.each { |column, value| line[CSV_DATED_COLUMNS.fetch(column)] = value }
      line
    end

    def money(cents)
      FinanceExports.money(cents.to_i)
    end
  end
end

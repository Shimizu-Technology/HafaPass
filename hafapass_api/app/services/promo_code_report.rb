# frozen_string_literal: true

# Per-code results for the organizer codes page and its CSV. Counts sold
# orders only (completed, partially refunded or refunded), leaving out
# test-mode card payments in production like the other sales reports:
# - uses: orders placed with the code
# - tickets: tickets on those orders
# - discount_cents: total the code took off
# - gross_cents: ticket and item sales on those orders before the code
# - net_cents: gross minus the discount (sales after the code)
# - refunded_cents: refunds issued on those orders since
class PromoCodeReport
  SOLD_STATUSES = %w[completed partially_refunded refunded].freeze
  EMPTY = { uses: 0, tickets: 0, discount_cents: 0, gross_cents: 0, net_cents: 0, refunded_cents: 0 }.freeze

  def self.for(codes)
    new(codes).call
  end

  def initialize(codes)
    @ids = codes.map(&:id)
  end

  def call
    return {} if @ids.empty?

    sold = Order.excluding_test_payments.where(promo_code_id: @ids, status: SOLD_STATUSES)
    totals = sold.group(:promo_code_id)
      .pluck(:promo_code_id, Arel.sql("COUNT(*)"), Arel.sql("SUM(discount_cents)"), Arel.sql("SUM(subtotal_cents)"),
        Arel.sql("SUM(refund_amount_cents)"))
    tickets = OrderItem.item_ticket.joins(:order).merge(sold).group("orders.promo_code_id").sum(:quantity)

    totals.to_h do |id, uses, discount, gross, refunded|
      [id, {
        uses: uses.to_i, tickets: tickets.fetch(id, 0).to_i, discount_cents: discount.to_i, gross_cents: gross.to_i,
        net_cents: gross.to_i - discount.to_i, refunded_cents: refunded.to_i
      }]
    end
  end
end

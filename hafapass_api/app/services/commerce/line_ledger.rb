# frozen_string_literal: true

module Commerce
  # What the buyer funded on one order line, by ledger component, and what is
  # left of it after succeeded refunds. Components are, in order, organizer
  # proceeds, the buyer's service fee, the organizer's absorbed share of the
  # fee, and tax (RefundItem's columns).
  #
  # The buyer pays the discounted price, the buyer fee and tax. The absorbed
  # fee is taken out of the discounted price, so it is funded only up to that
  # price: with a 100% promo the buyer funded nothing but the buyer fee, and
  # a refund of the line returns only buyer fee. Allocations go through
  # BoundedAllocator, which keeps each component within what is left and
  # never puts a cent on a component with nothing left.
  module LineLedger
    COMPONENTS = %i[organizer_proceeds_cents fee_cents organizer_fee_cents tax_cents].freeze

    module_function

    def funded(item)
      net = [item.subtotal_cents - item.discount_cents, 0].max
      absorbed = item.organizer_fee_cents.clamp(0, net)
      [net - absorbed, item.fee_cents, absorbed, item.tax_cents]
    end

    def used(item)
      sums = RefundItem.joins(:refund).where(order_item_id: item.id, refunds: { status: Refund.statuses[:succeeded] })
        .pick(*COMPONENTS.map { |column| Arel.sql("COALESCE(SUM(refund_items.#{column}), 0)") })
      Array(sums).map(&:to_i)
    end

    # Each component's remainder, and the line's remainder, which an older
    # allocation on an unfunded component can make smaller than their sum.
    def remaining(item)
      funded_amounts = funded(item)
      used_amounts = used(item)
      components = funded_amounts.zip(used_amounts).map { |funded_cents, used_cents| [funded_cents - used_cents, 0].max }
      [components, [[funded_amounts.sum - used_amounts.sum, 0].max, components.sum].min]
    end

    # Pending pro-rated pass refunds already reserved on this line.
    def reserved_pass_night_cents(item, except_refund_id: nil)
      ticket_ids = item.tickets.pluck(:id).to_set
      refunds = Refund.where(order_id: item.order_id, status: :pending).where("refunds.provider_payload ? 'pass_night'")
      refunds = refunds.where.not(id: except_refund_id) if except_refund_id
      refunds.sum { |refund| refund.pass_night_shares.sum { |ticket_id, cents| ticket_ids.include?(ticket_id) ? cents : 0 } }
    end

    # What a new refund can still take from this line.
    def capacity(item, except_refund_id: nil)
      [remaining(item).last - reserved_pass_night_cents(item, except_refund_id: except_refund_id), 0].max
    end

    # Components for amount_cents of this line, within what is left.
    def allocate(item, amount_cents)
      components, left = remaining(item)
      raise BoundedAllocator::OutOfBounds, "amount exceeds what is left on the line" if amount_cents > left

      BoundedAllocator.call(amount_cents, components)
    end
  end
end

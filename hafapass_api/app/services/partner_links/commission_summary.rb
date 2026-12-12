# frozen_string_literal: true

module PartnerLinks
  # Booked partner commission per partner over a set of attributed sales:
  # earned less reversals plus authorized credits, with payouts kept
  # separate. The organizer partner list, the partner sales report and its
  # CSV all read this one calculation.
  #
  # p1.14 splits the reversal total by source (`refund_reversed_cents` and
  # `dispute_reversed_cents`), exposes approved credits as `credited_cents`,
  # and the net as `net_reversed_cents` (`refund + dispute - credits`).
  # `booked_cents` is `earned - net_reversed`. `open_review_cents` is the
  # live over-reversal flagged on an open `commission_over_reversed`
  # exception.
  #
  # Production leaves nonlive_stripe (test-mode) refund/dispute entries out,
  # matching `PartnerLinks::ReportService#in_payment_mode` and the shared
  # evaluator: a test-mode refund never reduces live booked commission on a
  # mixed-mode order. Paymentless and outside-production entries always
  # count. `reversal_credit` rows carry NULL direct FKs so they survive
  # the filter.
  module CommissionSummary
    EMPTY = {
      earned_cents: 0,
      refund_reversed_cents: 0,
      dispute_reversed_cents: 0,
      credited_cents: 0,
      net_reversed_cents: 0,
      booked_cents: 0,
      paid_out_cents: 0,
      open_review_cents: 0
    }.freeze

    module_function

    def call(attributions)
      with_consistent_snapshot do
        totals = ledger_totals(attributions)
        apply_review_totals!(totals, attributions)
        totals
      end
    end

    # Share one snapshot across `ledger_totals` and `apply_review_totals!`
    # so a concurrent credit commit cannot straddle the two reads (e.g., the
    # partner list and the CSV returning inconsistent `booked_cents` vs
    # `open_review_cents`). Inside a caller's transaction we inherit its
    # isolation (same contract as `ReportService#with_consistent_snapshot`).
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

    def ledger_totals(attributions)
      scope = PromoterCommissionEntry
        .joins("INNER JOIN referral_attributions ON referral_attributions.order_id = promoter_commission_entries.order_id " \
          "AND referral_attributions.promoter_id = promoter_commission_entries.promoter_id")
        .where(referral_attributions: { id: attributions.select(:id) })
      scope = in_payment_mode(scope)
      scope.group("promoter_commission_entries.promoter_id", "promoter_commission_entries.kind")
        .sum(:amount_cents)
        .each_with_object(Hash.new { |hash, key| hash[key] = EMPTY.dup }) do |((promoter_id, kind), cents), hash|
          row = hash[promoter_id]
          case kind
          when "earned" then row[:earned_cents] += cents
          when "refund_reversal" then row[:refund_reversed_cents] -= cents
          when "dispute_reversal" then row[:dispute_reversed_cents] -= cents
          when "reversal_credit" then row[:credited_cents] += cents
          when "payout" then row[:paid_out_cents] += cents.abs
          end
          row[:net_reversed_cents] = row[:refund_reversed_cents] + row[:dispute_reversed_cents] - row[:credited_cents]
          row[:booked_cents] = row[:earned_cents] - row[:net_reversed_cents]
        end
    end

    # Open `commission_over_reversed` exceptions on orders in the attribution
    # set add the latest excess to each partner's `open_review_cents`.
    def apply_review_totals!(totals, attributions)
      rows = ReconciliationException
        .where(code: Commerce::CommissionReversalException::CODE,
          status: ReconciliationException.statuses[:open])
        .where(order_id: attributions.select(:order_id)).to_a
      rows.each do |issue|
        promoter_id = issue.details["promoter_id"]
        excess = issue.details["excess_cents"].to_i
        next if promoter_id.nil?

        row = (totals[promoter_id] ||= EMPTY.dup)
        row[:open_review_cents] += excess
      end
    end

    # Ledger rows for a nonlive_stripe (test-mode) refund/dispute are left
    # out in production. Paymentless rows (cash/manual) and kind-4 credits
    # (NULL direct FKs) always count.
    def in_payment_mode(scope)
      return scope unless live_only?

      scope
        .where("promoter_commission_entries.refund_id IS NULL OR promoter_commission_entries.refund_id IN (?)",
          Refund.where("payment_id IS NULL OR payment_id NOT IN (?)", Payment.nonlive_stripe.select(:id)).select(:id))
        .where("promoter_commission_entries.dispute_id IS NULL OR promoter_commission_entries.dispute_id IN (?)",
          Dispute.where("payment_id IS NULL OR payment_id NOT IN (?)", Payment.nonlive_stripe.select(:id)).select(:id))
    end

    def live_only?
      Rails.env.production?
    end
  end
end

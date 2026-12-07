# frozen_string_literal: true

module PartnerLinks
  # Booked partner commission per partner over a set of attributed sales:
  # earned less reversals, with payouts kept separate. The organizer partner
  # list, the partner sales report and its CSV all read this one calculation.
  module CommissionSummary
    EMPTY = { earned_cents: 0, reversed_cents: 0, booked_cents: 0, paid_out_cents: 0 }.freeze

    module_function

    # `attributions` is a ReferralAttribution relation (one row per sale).
    # Only ledger rows for the attributed partner on those sales count.
    def call(attributions)
      PromoterCommissionEntry
        .joins("INNER JOIN referral_attributions ON referral_attributions.order_id = promoter_commission_entries.order_id " \
          "AND referral_attributions.promoter_id = promoter_commission_entries.promoter_id")
        .where(referral_attributions: { id: attributions.select(:id) })
        .group("promoter_commission_entries.promoter_id", "promoter_commission_entries.kind")
        .sum(:amount_cents)
        .each_with_object(Hash.new { |hash, key| hash[key] = EMPTY.dup }) do |((promoter_id, kind), cents), totals|
          row = totals[promoter_id]
          case kind
          when "earned" then row[:earned_cents] += cents
          when "refund_reversal" then row[:reversed_cents] -= cents
          when "payout" then row[:paid_out_cents] += cents.abs
          end
          row[:booked_cents] = row[:earned_cents] - row[:reversed_cents]
        end
    end
  end
end

# frozen_string_literal: true

module PartnerLinks
  # Booked partner commission per partner over a set of attributed sales:
  # earned less reversals plus authorized credits, with payouts kept
  # separate. The organizer partner list, the partner sales report and its
  # CSV all read this one calculation.
  #
  # p1.14 adds `dispute_reversal` (kind 3) alongside `refund_reversal`
  # (kind 1) and `reversal_credit` (kind 4) as a positive offset. Production
  # leaves nonlive_stripe (test-mode) refund/dispute entries out, matching
  # `PartnerLinks::ReportService#in_payment_mode`: a test-mode refund never
  # reduces live booked commission on a mixed-mode order. Paymentless and
  # outside-production (QA) entries always count.
  module CommissionSummary
    EMPTY = { earned_cents: 0, reversed_cents: 0, credited_cents: 0, booked_cents: 0, paid_out_cents: 0 }.freeze

    module_function

    def call(attributions)
      scope = PromoterCommissionEntry
        .joins("INNER JOIN referral_attributions ON referral_attributions.order_id = promoter_commission_entries.order_id " \
          "AND referral_attributions.promoter_id = promoter_commission_entries.promoter_id")
        .where(referral_attributions: { id: attributions.select(:id) })
      scope = in_payment_mode(scope, attribution_relation: attributions)
      scope.group("promoter_commission_entries.promoter_id", "promoter_commission_entries.kind")
        .sum(:amount_cents)
        .each_with_object(Hash.new { |hash, key| hash[key] = EMPTY.dup }) do |((promoter_id, kind), cents), totals|
          row = totals[promoter_id]
          case kind
          when "earned" then row[:earned_cents] += cents
          when "refund_reversal", "dispute_reversal" then row[:reversed_cents] -= cents
          when "reversal_credit" then row[:credited_cents] += cents
          when "payout" then row[:paid_out_cents] += cents.abs
          end
          row[:booked_cents] = row[:earned_cents] - (row[:reversed_cents] - row[:credited_cents])
        end
    end

    # Ledger rows for a nonlive_stripe (test-mode) refund/dispute are left out
    # in production. Paymentless rows (cash/manual) always count.
    # `reversal_credit` rows have NULL direct FKs so they never filter out.
    def in_payment_mode(scope, attribution_relation:)
      return scope unless live_only?

      _ = attribution_relation # retained so the signature is stable for readers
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

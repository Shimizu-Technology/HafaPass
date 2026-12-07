# frozen_string_literal: true

module Commerce
  # p1.14. When the shared commission reversal evaluator reports an excess
  # (net booked > target, so the previously-booked commission reversal is
  # larger than what the live sale now supports), persist an open finance
  # exception so a scoped `:manage_finance` reviewer can authorize a credit.
  # The exception never resolves itself; a late refund that brings target
  # back up reduces the excess amount for display but the open exception
  # stays until finance approves the credit.
  class CommissionReversalException
    CODE = "commission_over_reversed"

    def self.record_excess!(order, result, source:)
      attribution = order.referral_attribution
      return unless attribution

      issue = ReconciliationException.where(order_id: order.id, code: CODE, status: ReconciliationException.statuses[:open]).first
      details = {
        promoter_id: attribution.promoter_id,
        referral_attribution_id: attribution.id,
        target_cents: result.target_cents,
        net_booked_cents: result.net_booked_cents,
        excess_cents: result.excess_cents,
        source_type: source.class.name,
        source_id: source.id
      }
      if issue
        issue.update!(details: issue.details.merge("excess_cents" => result.excess_cents,
          "target_cents" => result.target_cents, "net_booked_cents" => result.net_booked_cents,
          "updated_source_type" => source.class.name, "updated_source_id" => source.id))
        return issue
      end

      ReconciliationException.create!(
        order: order, code: CODE,
        actual_amount_cents: result.excess_cents,
        actual_currency: order.currency,
        details: details
      )
    end
  end
end

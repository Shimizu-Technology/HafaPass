# frozen_string_literal: true

module Commerce
  # p1.14. Finance-authorized reversal credit path. Runs under the sale lock
  # (organization -> event -> order) and, inside that transaction, rechecks
  # the scoped `:manage_finance` permission, reloads the attribution and the
  # dispute, recomputes the live excess with the shared evaluator (pure,
  # read-only), and posts one `reversal_credit` ledger row for the capped
  # amount. For a late-win approval the service persists the approved
  # exclusion so the originally-booked `dispute_reversal` deduction and the
  # resolving `reversal_credit` cancel in `deductions - credits` (so a later
  # refund posts its own deduction without re-collecting the resolved loss).
  class CommissionCreditAuthorization
    class Error < StandardError; end
    class Forbidden < Error; end
    class Invalid < Error; end
    class Conflict < Error; end

    def self.call(**)
      new(**).call
    end

    attr_reader :order, :actor, :reason, :request_key, :request_payload, :dispute, :authorized_cents

    def initialize(order:, actor:, reason:, request_key:, request_payload:, dispute: nil, authorized_cents: nil)
      @order = order
      @actor = actor
      @reason = reason.to_s.strip
      @request_key = request_key.to_s.strip
      @request_payload = request_payload
      @dispute = dispute
      @authorized_cents = parse_authorized_cents(authorized_cents)
    end

    def call
      preflight!
      PromoterCommissionAdjustment.transaction do
        order.event.organization.lock!("FOR NO KEY UPDATE")
        order.event.lock!
        order.lock!
        apply_under_lock!
      end
    end

    private

    # Strict nonnegative integer parsing - never crash 500 on a string/decimal
    # over the HTTP boundary.
    def parse_authorized_cents(value)
      return nil if value.nil? || value.to_s.strip.empty?
      raise Invalid, "authorized_cents must be a nonnegative integer" unless /\A\d+\z/.match?(value.to_s.strip)

      Integer(value.to_s.strip, 10)
    end

    def preflight!
      raise Invalid, "reason is required" if reason.empty? || reason.length > 500
      raise Invalid, "request key is required" if request_key.empty?
      raise Invalid, "request key is too long" if request_key.length > 128
    end

    def apply_under_lock!
      recheck_permission!
      recheck_scope!

      existing = PromoterCommissionAdjustment.lock("FOR NO KEY UPDATE").find_by(order_id: order.id, request_key: request_key)
      if existing
        raise Conflict, "replay payload mismatch" unless existing.request_digest == request_digest
        return build_response(existing, replay: true)
      end

      # Snapshot the live target/excess BEFORE the adjustment persists. For a
      # late-win the dispute is still in the pool at this point.
      target_before, excess_before = snapshot_state
      validate_late_win_dispute! if dispute

      # Create the adjustment row. For a late-win the row carries dispute_id,
      # which `CommissionReversal#approved_exclusion_dispute_ids` reads to
      # drop the resolved loss from the target pool in the recompute below.
      adjustment = PromoterCommissionAdjustment.create!(
        order: order, referral_attribution: attribution, authorized_by_user: actor,
        reconciliation_exception: scoped_exception, dispute: dispute,
        request_key: request_key, request_digest: request_digest,
        approved_reason: reason,
        authorized_credit_cents: authorized_credit_budget(target_before, excess_before),
        approved_at: Time.current
      )

      # Recompute AFTER the adjustment persists. Late-win: target drops by
      # the reduction attributable to this approval.
      target_after, excess_after = snapshot_state

      credit_cents = compute_credit_cents(
        target_before: target_before, target_after: target_after,
        excess_before: excess_before, excess_after: excess_after,
        authorized: adjustment.authorized_credit_cents
      )
      post_credit!(adjustment, credit_cents) if credit_cents.positive?

      if dispute && late_win_exception
        late_win_exception.update!(details: late_win_exception.details.merge(
          "approved_by_user_id" => actor.id,
          "approved_at" => Time.current.iso8601,
          "adjustment_id" => adjustment.id,
          "credit_cents" => credit_cents,
          "authorized_credit_cents" => adjustment.authorized_credit_cents
        ))
        FinancialIntegrity.with_evidence(:evidence_resolution, late_win_exception.id) do
          late_win_exception.resolve!
        end
      end

      resolve_over_reversal_exception!(adjustment, credit_cents)

      AuditLogger.record!(action: "commission_credit.approved", auditable: adjustment,
        actor: actor, organization: order.event.organization, event: order.event,
        outcome: "succeeded", deduplication_key: "commission_credit:#{adjustment.id}",
        after_data: { authorized_credit_cents: adjustment.authorized_credit_cents, credit_cents: credit_cents },
        metadata: { order_id: order.id, promoter_id: attribution.promoter_id,
          dispute_id: dispute&.id, request_key: request_key })

      build_response(adjustment, replay: false)
    end

    # The adjustment's authorized budget bounds every credit posted against
    # it across keys. For an explicit request, honor it (capped at the natural
    # cap for the path); otherwise default to the live cap.
    def authorized_credit_budget(target_before, excess_before)
      live_cap = [excess_before, 0].max
      if authorized_cents.nil?
        live_cap
      else
        raise Invalid, "authorized_cents exceeds live cap" if authorized_cents > live_cap
        authorized_cents
      end
    end

    def recheck_permission!
      unless OrganizationAuthorization.allowed?(user: actor, organization: order.event.organization,
          permission: :manage_finance, event: order.event)
        raise Forbidden, "scoped manage_finance required"
      end
    end

    def recheck_scope!
      @attribution = order.reload.referral_attribution
      raise Invalid, "attribution not found" unless @attribution
      raise Invalid, "order is not a fulfilled sale" unless fulfilled_sale?
      if dispute
        @dispute = order.disputes.find_by(id: dispute.id)
        raise Invalid, "dispute scope mismatch" unless @dispute
      end
    end

    def fulfilled_sale?
      order.completed_at.present? || %w[completed refunded partially_refunded].include?(order.status.to_s)
    end

    def attribution
      @attribution ||= order.referral_attribution
    end

    # Pure read-only evaluator (never writes).
    def snapshot_state
      result = CommissionReversal.evaluate(order: order)
      [result.target_cents, result.excess_cents]
    end

    def validate_late_win_dispute!
      raise Invalid, "dispute scope mismatch" unless dispute.order_id == order.id
      raise Invalid, "dispute must be late-won" if dispute.loss_reversed_at.nil?
      raise Invalid, "late-win review not open" unless late_win_exception&.open?
      raise Invalid, "dispute's payment must own the sale" unless dispute.payment_id &&
        SaleEffectHold.owner?(dispute.payment_id)
      raise Invalid, "dispute loss was not booked" unless dispute_loss_booked?
      if PromoterCommissionAdjustment.where(dispute_id: dispute.id).exists?
        raise Conflict, "late-win already resolved for this dispute"
      end
    end

    def dispute_loss_booked?
      PromoterCommissionSaleEffect.exists?(order_id: order.id, dispute_id: dispute.id) ||
        PromoterCommissionEntry.exists?(order_id: order.id, kind: PromoterCommissionEntry.kinds[:dispute_reversal],
          dispute_id: dispute.id)
    end

    def compute_credit_cents(target_before:, target_after:, excess_before:, excess_after:, authorized:)
      base_cap = if dispute
        # Reduction attributable to this approval, bounded by the live excess
        # after exclusion so a prior over-reversal cannot be swept in.
        [target_before - target_after, excess_after].min
      else
        # The live excess before approval (ordinary over-reversal).
        excess_before
      end
      base_cap = [base_cap, 0].max
      [authorized, base_cap].min
    end

    # Resolve or update the `commission_over_reversed` finance exception so
    # the organizer report's `open_review_cents` reflects the current state.
    # A live excess greater than zero keeps the exception open with updated
    # details; a fully-credited over-reversal closes it.
    def resolve_over_reversal_exception!(adjustment, credit_cents)
      issue = ReconciliationException.where(order_id: order.id,
        code: CommissionReversalException::CODE,
        status: ReconciliationException.statuses[:open]).first
      return unless issue

      current = CommissionReversal.evaluate(order: order)
      if current.excess_cents.positive?
        issue.update!(details: issue.details.merge(
          "excess_cents" => current.excess_cents,
          "target_cents" => current.target_cents,
          "net_booked_cents" => current.net_booked_cents,
          "last_credit_adjustment_id" => adjustment.id,
          "last_credit_cents" => credit_cents
        ))
      else
        issue.update!(details: issue.details.merge(
          "excess_cents" => 0,
          "resolved_by_adjustment_id" => adjustment.id,
          "credit_cents" => credit_cents
        ))
        issue.resolve!
      end
    end

    def post_credit!(adjustment, credit_cents)
      PromoterCommissionEntry.create!(
        promoter: attribution.promoter, order: order,
        kind: :reversal_credit, amount_cents: credit_cents, currency: order.currency,
        idempotency_key: "commission:credit:#{adjustment.id}",
        occurred_at: Time.current,
        commission_adjustment_id: adjustment.id,
        authorized_by_user_id: actor.id,
        authorization_reason: reason
      )
    end

    def scoped_exception
      dispute ? (late_win_exception || finance_exception) : finance_exception
    end

    def finance_exception
      @finance_exception ||= ReconciliationException.where(order_id: order.id,
        code: CommissionReversalException::CODE,
        status: ReconciliationException.statuses[:open]).first_or_create!(
          order: order, code: CommissionReversalException::CODE, status: :open,
          details: { promoter_id: attribution.promoter_id,
            referral_attribution_id: attribution.id }
        )
    end

    def late_win_exception
      return nil unless dispute

      @late_win_exception ||= ReconciliationException.where(order_id: order.id,
        code: "dispute_late_win").where("details ->> 'dispute_id' = ?", dispute.id.to_s).first
    end

    # Request digest includes only the scoped semantic payload. Request key is
    # NOT part of the digest - a second `request_key` with the same scoped
    # payload still gets its own adjustment row, and the budget is capped
    # against the live excess under the lock (not against a prior digest).
    def request_digest
      @request_digest ||= begin
        semantic = request_payload.reject { |k, _| k.to_s == "request_key" }.sort.to_h
        Digest::SHA256.hexdigest(semantic.to_json)
      end
    end

    def build_response(adjustment, replay:)
      {
        adjustment_id: adjustment.id,
        order_id: adjustment.order_id,
        promoter_id: attribution.promoter_id,
        dispute_id: adjustment.dispute_id,
        request_key: adjustment.request_key,
        authorized_credit_cents: adjustment.authorized_credit_cents,
        credit_posted_cents: adjustment.credited_cents,
        remaining_authorized_cents: adjustment.remaining_cents,
        replay: replay
      }
    end
  end
end

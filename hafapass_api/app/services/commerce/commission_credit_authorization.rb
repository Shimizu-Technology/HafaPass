# frozen_string_literal: true

module Commerce
  # p1.14. Finance-authorized reversal credit path. Runs under the sale lock
  # (organization -> event -> order), rechecks the scoped `:manage_finance`
  # permission, computes the live excess with the shared evaluator, posts one
  # `reversal_credit` ledger row for the capped amount, and - for a late-win
  # approval - persists an approved exclusion so the previously-booked
  # dispute reversal is no longer counted in future net booked calculations.
  # An idempotent replay returns the stored credit for the same scoped payload.
  class CommissionCreditAuthorization
    class Error < StandardError; end
    class Forbidden < Error; end
    class Invalid < Error; end
    class Conflict < Error; end

    def self.call(**)
      new(**).call
    end

    attr_reader :order, :actor, :reason, :request_key, :request_payload, :dispute, :lookup

    def initialize(order:, actor:, reason:, request_key:, request_payload:, dispute: nil, authorized_cents: nil)
      @order = order
      @actor = actor
      @reason = reason.to_s.strip
      @request_key = request_key.to_s.strip
      @request_payload = request_payload
      @dispute = dispute
      @authorized_cents = authorized_cents
    end

    def call
      validate!
      PromoterCommissionAdjustment.transaction do
        order.event.organization.lock!("FOR NO KEY UPDATE")
        order.event.lock!
        order.lock!
        apply!
      end
    end

    private

    def validate!
      raise Invalid, "reason is required" if reason.empty? || reason.length > 500
      raise Invalid, "request key is required" if request_key.empty?
      raise Invalid, "attribution not found" unless attribution
      unless OrganizationAuthorization.allowed?(user: actor, organization: order.event.organization,
          permission: :manage_finance, event: order.event)
        raise Forbidden, "scoped manage_finance required"
      end
    end

    def attribution
      @attribution ||= order.referral_attribution
    end

    def apply!
      recompute
      existing = PromoterCommissionAdjustment.lock("FOR NO KEY UPDATE").find_by(request_key: request_key)
      if existing
        raise Conflict, "replay payload mismatch" unless existing.request_digest == request_digest
        raise Conflict, "replay scope mismatch" unless existing.order_id == order.id
        return build_response(existing, replay: true)
      end

      excess = @excess_cents
      authorized = @authorized_cents || excess
      raise Invalid, "nothing to credit" if excess.zero? && authorized.zero? && dispute.nil?

      # Scope guard for late-win exclusion.
      if dispute
        raise Invalid, "dispute scope mismatch" unless dispute.order_id == order.id
        raise Invalid, "dispute must be late-won" if dispute.loss_reversed_at.nil?
        raise Invalid, "late-win review not open" unless late_win_exception
        if PromoterCommissionAdjustment.where(dispute_id: dispute.id).exists?
          raise Conflict, "late-win already resolved for this dispute"
        end
      end

      adjustment = PromoterCommissionAdjustment.create!(
        order: order, referral_attribution: attribution, authorized_by_user: actor,
        reconciliation_exception: finance_exception, dispute: dispute,
        request_key: request_key, request_digest: request_digest,
        approved_reason: reason, authorized_credit_cents: authorized, approved_at: Time.current
      )

      credit_cents = compute_credit_cents(authorized)
      post_credit!(adjustment, credit_cents) if credit_cents.positive?

      if dispute
        # Preserve the original lost status; mark the loss approved-excluded.
        finance_exception.update!(details: finance_exception.details.merge(
          "approved_exclusion_dispute_ids" => Array(finance_exception.details["approved_exclusion_dispute_ids"]) + [dispute.id],
          CommissionReversal::APPROVED_EXCLUSION_METADATA => Time.current.iso8601
        ))
      end

      AuditLogger.record!(action: "commission_credit.approved", auditable: adjustment,
        actor: actor, organization: order.event.organization, event: order.event,
        outcome: "succeeded", deduplication_key: "commission_credit:#{adjustment.id}",
        after_data: { authorized_credit_cents: authorized, credit_cents: credit_cents },
        metadata: { order_id: order.id, promoter_id: attribution.promoter_id,
          dispute_id: dispute&.id, request_key: request_key })

      build_response(adjustment, replay: false)
    end

    def recompute
      result = CommissionReversal.call(order: order, source: dispute || refund_for_recompute)
      @target_cents = result.target_cents
      @net_booked_cents = result.net_booked_cents
      @excess_cents = result.excess_cents
    end

    def refund_for_recompute
      Refund.where(order_id: order.id, status: :succeeded).order(id: :desc).first || OpenStruct.new(order: order, payment_id: nil)
    end

    def compute_credit_cents(authorized)
      remaining = authorized - PromoterCommissionAdjustment.where(request_digest: request_digest).sum(:authorized_credit_cents)
      [@excess_cents, authorized, remaining >= 0 ? authorized : 0].min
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
      @late_win_exception ||= ReconciliationException.where(order_id: order.id,
        code: "dispute_late_win").where("details ->> 'dispute_id' = ?", dispute.id.to_s).first
    end

    def request_digest
      @request_digest ||= Digest::SHA256.hexdigest(request_payload.to_json)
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

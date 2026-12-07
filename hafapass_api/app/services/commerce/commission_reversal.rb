# frozen_string_literal: true

module Commerce
  # p1.14. The shared commission reversal evaluator. `RefundCreator`,
  # `StripeWebhookProcessor` (dispute lost) and `SaleEffectHold.release!` all
  # call it with the full sale lock prefix held. The evaluator rereads every
  # dependency (the attribution, ledger rows, the funded line components, the
  # sale-owned refunds and disputes, open evidence holds, the applied journal)
  # inside that transaction and never caches state across calls.
  #
  # A single call computes:
  #
  #   * `eligible_base_cents` - the total eligible organizer proceeds across
  #     non-donation lines, after subtracting authoritative sale-owned
  #     RefundItem allocations, then allocating the unitemized refund+dispute
  #     residual over each line's remaining components with exact integer
  #     ratios (donation lines are in the prorating denominator so a 100%
  #     promo cannot leak unfunded organizer proceeds into the reversal).
  #   * `target_cents` - the cumulative target reversal, rounded only at the
  #     end (half-cent upward) and capped at the original earn. For a new
  #     snapshot sale this is `(bps_snapshot / 10_000) * eligible_base`. A
  #     fulfilled legacy sale uses `earn * returned_base / original_base`
  #     (guarded against a zero denominator or zero earn).
  #   * `net_booked_cents` - current deductions minus credits that count
  #     toward this live reversal (an approved exclusion for a late-won loss
  #     stays in `credits` but its original `dispute_reversal` deduction is
  #     also excluded from `deductions`, so later refund deductions can post
  #     without re-collecting the resolved loss).
  #   * `new_amount_cents` - `target - net_booked` clipped at zero. If
  #     negative the caller flags the excess for finance review without
  #     touching the ledger.
  class CommissionReversal
    APPROVED_EXCLUSION_METADATA = "reversed_loss_approved_at"

    SaleEffectIdentity = Struct.new(:kind, :id, :key) do
      def refund? = kind == :refund
      def dispute? = kind == :dispute
    end

    SaleEffectResult = Struct.new(:new_amount_cents, :target_cents, :eligible_base_cents, :net_booked_cents,
      :excess_cents, :effect, :earned_cents, :bps_snapshot, :legacy_base_cents) do
      def applied? = effect.present?
      def excess? = excess_cents.positive?
    end

    # Build an identity for the live payment-mode source. Direct refund:
    # `refund_id`. Dispute (live or held release): `dispute_id`.
    def self.identity_for_refund(refund)
      SaleEffectIdentity.new(:refund, refund.id, "commission:refund:#{refund.id}")
    end

    def self.identity_for_dispute(dispute)
      SaleEffectIdentity.new(:dispute, dispute.id, "commission:dispute:#{dispute.id}")
    end

    # Count only live-mode refunds/disputes in production. Paymentless
    # (cash/manual) effects always count. Outside production every effect
    # counts (test-mode QA).
    def self.live_payment_mode?(payment_id)
      return true if payment_id.nil?
      return true unless Rails.env.production?

      !Payment.nonlive_stripe.where(id: payment_id).exists?
    end

    def self.call(order:, source:, applied_at: Time.current)
      new(order: order, source: source, applied_at: applied_at).call
    end

    attr_reader :order, :source, :attribution

    def initialize(order:, source:, applied_at: Time.current)
      @order = order
      @source = source
      @applied_at = applied_at
      @attribution = order.referral_attribution
    end

    def call
      return skip_result unless attribution
      return skip_result unless source_counts_in_live_mode?

      target, base, legacy_base, earn, bps = compute_target
      deductions, credits = net_booked_components
      net_booked = deductions - credits
      new_amount = target - net_booked
      excess = new_amount.negative? ? -new_amount : 0
      posted_amount = new_amount.positive? ? new_amount : 0
      effect = post_effect!(posted_amount) if posted_amount.positive?
      SaleEffectResult.new(posted_amount, target, base, net_booked, excess, effect, earn, bps, legacy_base)
    end

    private

    def skip_result
      SaleEffectResult.new(0, 0, 0, 0, 0, nil, 0, nil, 0)
    end

    # A dispute or refund on a nonlive_stripe test-mode payment never changes
    # live booked commission in production.
    def source_counts_in_live_mode?
      payment_id = source.respond_to?(:payment_id) ? source.payment_id : nil
      self.class.live_payment_mode?(payment_id)
    end

    def identity
      @identity ||= case source
      when Refund then self.class.identity_for_refund(source)
      when Dispute then self.class.identity_for_dispute(source)
      else
        raise ArgumentError, "unsupported source #{source.class}"
      end
    end

    def post_effect!(new_amount_cents)
      ledger = PromoterCommissionEntry.find_or_create_by!(idempotency_key: identity.key) do |entry|
        entry.promoter = attribution.promoter
        entry.order = order
        entry.kind = identity.refund? ? :refund_reversal : :dispute_reversal
        entry.amount_cents = -new_amount_cents
        entry.currency = order.currency
        entry.occurred_at = @applied_at
        if identity.refund?
          entry.refund_id = source.id
        else
          entry.dispute_id = source.id
        end
      end

      journal = PromoterCommissionSaleEffect.create!(
        order: order,
        referral_attribution: attribution,
        promoter: attribution.promoter,
        refund_id: identity.refund? ? source.id : nil,
        dispute_id: identity.dispute? ? source.id : nil,
        reversed_cents: new_amount_cents,
        applied_at: @applied_at
      )
      [ledger, journal]
    rescue ActiveRecord::RecordNotUnique
      # Another transaction wrote the identity concurrently. Idempotent.
      nil
    end

    # ---------- Target ----------

    def compute_target
      base, legacy_base = eligible_base_components
      earn = earned_cents
      snapshot = attribution.commission_bps_snapshot
      if snapshot
        bps = snapshot
        target_raw = Rational(base * bps, 10_000)
      elsif legacy_base.positive? && earn.positive?
        bps = nil
        target_raw = Rational(earn * base, legacy_base)
      else
        return [0, base, legacy_base, earn, snapshot]
      end
      target = half_up(target_raw)
      target = [target, earn].min
      [target, base, legacy_base, earn, bps]
    end

    def half_up(rational)
      value = rational.to_r
      num = value.numerator
      den = value.denominator
      quotient, remainder = num.divmod(den)
      doubled = remainder * 2
      quotient += 1 if doubled >= den
      quotient
    end

    def earned_cents
      order.promoter_commission_entries.earned.sum(:amount_cents)
    end

    # ---------- Eligible returned base ----------

    def eligible_base_components
      items = order.order_items.includes(:refund_items).order(:id).to_a
      funded = items.map { |item| LineLedger.funded(item) }
      ticket_or_catalog = items.map { |item| item.item_kind.to_s != "donation" }
      allocated = items.each_with_index.map do |item, idx|
        sum_components(item.refund_items.joins(:refund).merge(sale_refunds))
      end

      # Each component's remaining funded, clamped at 0.
      remaining = funded.each_with_index.map do |cells, idx|
        cells.zip(allocated[idx]).map { |a, b| [a - b, 0].max }
      end
      total_remaining = remaining.sum { |c| c.sum }

      # Unitemized refund residuals (sale-owned, succeeded) + eligible dispute losses.
      unitemized_refund = unallocated_refund_residual_cents
      unitemized_dispute = eligible_dispute_loss_cents
      unitemized_pool = unitemized_refund + unitemized_dispute
      unitemized_pool = total_remaining if unitemized_pool > total_remaining

      # Prorate the pool over each line's remaining components proportional to
      # funded totals (donation funded totals are in the denominator, which
      # prevents 100%-promo donation lines from inflating organizer base).
      line_funded_totals = funded.map { |cells| cells.sum }
      line_remaining_totals = remaining.map { |cells| cells.sum }
      line_pool = allocate_proportional(unitemized_pool, line_remaining_totals)

      # Returned proceeds per line = organizer_proceeds (component 0) used up by
      # itemized allocations + the share of the unitemized pool that lands on
      # the organizer_proceeds component after the within-line allocator.
      itemized_proceeds = allocated.map { |cells| cells[0] }
      # Compute returned organizer proceeds added by the unitemized pool per
      # line, allocating within each line across its remaining components in
      # funded order (organizer, buyer fee, absorbed, tax).
      unitemized_proceeds = line_pool.each_with_index.map do |line_amount, idx|
        next 0 unless line_amount.positive?

        split = BoundedAllocator.call(line_amount, remaining[idx])
        split[0]
      end
      returned_proceeds = itemized_proceeds.each_with_index.map { |cents, idx| ticket_or_catalog[idx] ? cents + unitemized_proceeds[idx] : 0 }

      eligible = returned_proceeds.sum
      original_eligible = funded.each_with_index.sum { |cells, idx| ticket_or_catalog[idx] ? cells[0] : 0 }
      [eligible, original_eligible]
    end

    def sum_components(relation)
      relation.pick(
        *LineLedger::COMPONENTS.map { |column| Arel.sql("COALESCE(SUM(refund_items.#{column}), 0)") }
      ).then { |row| row.nil? ? Array.new(LineLedger::COMPONENTS.length, 0) : row.map(&:to_i) }
    end

    def allocate_proportional(total, weights)
      return Array.new(weights.length, 0) unless total.positive?
      return BoundedAllocator.call(total, weights) if total <= weights.sum

      BoundedAllocator.call(weights.sum, weights)
    end

    # The sale-owned succeeded refunds that count in this calculation. Held
    # refunds (open never_fulfilled_sale_effects_held) are not included; they
    # only count on release. The refund currently being applied is never
    # excluded, even if its hold is about to resolve in the same transaction.
    # Only live-mode (and paymentless) refunds count in production.
    def sale_refunds
      refunds = order.refunds.succeeded.on_sale.owned_by_sale.excluding_repayment_fenced
      excluded = held_source_ids(:refund) - [current_refund_id].compact
      refunds = refunds.where.not(id: excluded) if excluded.any?
      Commerce::CommissionReversal.live_only? ? refunds.where(payment_id: nil).or(refunds.where.not(payment_id: Payment.nonlive_stripe.select(:id))) : refunds
    end

    def sale_disputes_for_losses
      scope = order.disputes.lost.on_sale.owned_by_sale.excluding_repayment_fenced
      scope = scope.where(loss_reversed_at: nil)
      excluded = held_source_ids(:dispute) - [current_dispute_id].compact
      scope = scope.where.not(id: excluded) if excluded.any?
      scope = scope.where.not(id: approved_exclusion_ids) if approved_exclusion_ids.any?
      Commerce::CommissionReversal.live_only? ? scope.where.not(payment_id: Payment.nonlive_stripe.select(:id)).or(scope.where(payment_id: nil)) : scope
    end

    def current_refund_id
      source.id if source.is_a?(Refund)
    end

    def current_dispute_id
      source.id if source.is_a?(Dispute)
    end

    # Successful refund residual not already allocated to RefundItems (e.g. a
    # donation-only amount refund), with the refund payment-mode filter.
    def unallocated_refund_residual_cents
      refunds = sale_refunds.to_a
      refunds.sum do |refund|
        itemized = RefundItem.where(refund_id: refund.id).sum(:amount_cents)
        [refund.amount_cents - itemized, 0].max
      end
    end

    def eligible_dispute_loss_cents
      sale_disputes_for_losses.sum(:amount_cents)
    end

    # Sources currently sitting in an open sale-effects hold (one per source).
    def held_source_ids(kind)
      type = kind == :refund ? "Refund" : "Dispute"
      ReconciliationException.open.where(order_id: order.id,
        code: FinancialIntegrity::SALE_EFFECTS_HELD_CODE)
        .where("details ->> 'source_type' = ?", type)
        .pluck(Arel.sql("(details ->> 'source_id')::bigint")).compact
    end

    def approved_exclusion_ids
      PromoterCommissionAdjustment.where(order_id: order.id).where.not(dispute_id: nil).pluck(:dispute_id)
    end

    # ---------- Net booked ----------

    def net_booked_components
      entries = order.promoter_commission_entries
      exclusion_ids = approved_exclusion_ids
      # Deductions = refund_reversal + dispute_reversal, excluding resolved late-win losses.
      deductions_scope = entries.where(kind: [
        PromoterCommissionEntry.kinds[:refund_reversal],
        PromoterCommissionEntry.kinds[:dispute_reversal]
      ])
      deductions_scope = deductions_scope.where.not(dispute_id: exclusion_ids) if exclusion_ids.any?
      # Only count deductions whose payment counts in the current mode.
      deductions_scope = filter_entries_by_live_mode(deductions_scope)
      deductions = deductions_scope.sum(:amount_cents).abs

      credits_scope = entries.reversal_credit
      credits_scope = filter_entries_by_live_mode(credits_scope)
      credits = credits_scope.sum(:amount_cents)
      [deductions, credits]
    end

    # Filter ledger rows so a nonlive_stripe test-mode refund/dispute is left
    # out in production. Credits with no direct FK (always NULL on kind 4) are
    # always counted.
    def filter_entries_by_live_mode(scope)
      return scope unless Rails.env.production?

      live_refund_ids = Refund.where(order_id: order.id).where("payment_id IS NULL OR payment_id NOT IN (?)",
        Payment.nonlive_stripe.select(:id)).pluck(:id)
      live_dispute_ids = Dispute.where(order_id: order.id).where("payment_id IS NULL OR payment_id NOT IN (?)",
        Payment.nonlive_stripe.select(:id)).pluck(:id)
      scope.where("refund_id IS NULL OR refund_id IN (?)", live_refund_ids.presence || [-1])
        .where("dispute_id IS NULL OR dispute_id IN (?)", live_dispute_ids.presence || [-1])
    end

    def self.live_only?
      Rails.env.production?
    end
  end
end

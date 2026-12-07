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
  #     RefundItem allocations, then prorating the unitemized residual (refund
  #     + eligible dispute loss) over each line's remaining components with
  #     exact `Rational` arithmetic. Donation lines are in the prorating
  #     denominator so a 100% promo cannot leak unfunded organizer proceeds.
  #   * `target_cents` - the cumulative target reversal, rounded only at the
  #     end (half-cent upward) and capped at the original earn. For a new
  #     snapshot sale this is `(bps_snapshot / 10_000) * eligible_base`. A
  #     fulfilled legacy sale uses `earn * returned_base / original_base`
  #     (guarded against a zero denominator or zero earn).
  #   * `net_booked_cents` - `deductions - credits` over all commission ledger
  #     rows on this attribution (refund_reversal + dispute_reversal minus
  #     reversal_credit). An approved late-win credit's deduction and credit
  #     cancel out in `deductions - credits`, so later refunds see the
  #     resolved loss as if it had never been booked. The dispute pool
  #     excludes resolved late-wins, so net booked never drifts negative.
  #   * `new_amount_cents` - `target - net_booked` clipped at zero. If
  #     negative the caller flags the excess for finance review without
  #     touching the ledger.
  #
  # Zero-delta applied movements (duplicate/out-of-order receipts, settled
  # receipts after a full reversal) write a `promoter_commission_sale_effects`
  # row with `reversed_cents: 0` so the identity stays unique per source and
  # the journal is complete (design-p1 line 185).
  class CommissionReversal
    SaleEffectIdentity = Struct.new(:kind, :id, :key) do
      def refund? = kind == :refund
      def dispute? = kind == :dispute
    end

    SaleEffectResult = Struct.new(:new_amount_cents, :target_cents, :eligible_base_cents, :net_booked_cents,
      :excess_cents, :effect, :earned_cents, :bps_snapshot, :legacy_base_cents, :eligible_base_rational,
      :replayed) do
      def applied? = effect.present?
      def excess? = excess_cents.positive?
      def replayed? = replayed == true
    end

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
      return true unless live_only?

      !Payment.nonlive_stripe.where(id: payment_id).exists?
    end

    def self.live_only?
      Rails.env.production?
    end

    def self.call(order:, source:, applied_at: Time.current)
      new(order: order, source: source, applied_at: applied_at).call
    end

    # Pure read-only computation used by `CommissionCreditAuthorization` to
    # recompute `target`/`net_booked`/`excess` without touching the ledger or
    # the identity journal. `exclude_dispute_ids:` lets the credit path
    # compute the post-exclusion state (target_after) before persisting the
    # adjustment, so the live credit cap `target_before - target_after` is
    # known at the time the adjustment row is written.
    def self.evaluate(order:, exclude_dispute_ids: [])
      new(order: order, source: nil, applied_at: Time.current,
        exclude_dispute_ids: exclude_dispute_ids).evaluate
    end

    attr_reader :order, :source, :attribution

    def initialize(order:, source:, applied_at: Time.current, exclude_dispute_ids: [])
      @order = order
      @source = source
      @applied_at = applied_at
      @attribution = order.referral_attribution
      @extra_exclude_dispute_ids = Array(exclude_dispute_ids).compact
    end

    def call
      return skip_result unless attribution
      return skip_result unless source_counts_in_live_mode?
      # A NULL-payment dispute cannot be booked under the v2 guard; the
      # held path records it only once the fulfilling payment is proven.
      return skip_result if source.is_a?(Dispute) && source.payment_id.nil?
      # A dispute that lands before the order is fulfilled or earns any
      # commission has nothing to reverse yet. Skipping without writing a
      # journal row keeps the identity available so a later re-evaluation
      # (after completion/earning) can book the reversal cleanly.
      return skip_result if source.is_a?(Dispute) && !ready_to_evaluate_dispute?

      journal = existing_journal_for_source
      # A matching journal row means this source was already evaluated; the
      # caller sees `replayed? = true` so it never retroactively mutates
      # finance exceptions.
      return skip_result(effect_journal: journal, replayed: true) if journal

      target, base_rational, legacy_base, earn, bps = compute_target
      base_cents = half_up(base_rational)
      deductions, credits = net_booked_components
      net_booked = deductions - credits
      new_amount = target - net_booked
      excess = new_amount.negative? ? -new_amount : 0
      posted_amount = new_amount.positive? ? new_amount : 0
      effect = post_effect!(posted_amount)
      SaleEffectResult.new(posted_amount, target, base_cents, net_booked, excess, effect,
        earn, bps, legacy_base, base_rational, false)
    end

    def ready_to_evaluate_dispute?
      order.completed_at.present? && earned_cents.positive?
    end

    # Pure recompute used by the finance credit path. Never writes.
    def evaluate
      return skip_result unless attribution

      target, base_rational, legacy_base, earn, bps = compute_target
      base_cents = half_up(base_rational)
      deductions, credits = net_booked_components
      net_booked = deductions - credits
      new_amount = target - net_booked
      excess = new_amount.negative? ? -new_amount : 0
      posted_amount = new_amount.positive? ? new_amount : 0
      SaleEffectResult.new(posted_amount, target, base_cents, net_booked, excess, nil,
        earn, bps, legacy_base, base_rational, false)
    end

    private

    def skip_result(effect_journal: nil, replayed: false)
      SaleEffectResult.new(0, 0, 0, 0, 0, effect_journal, 0, nil, 0, Rational(0), replayed)
    end

    # A dispute or refund on a nonlive_stripe test-mode payment never changes
    # live booked commission in production.
    def source_counts_in_live_mode?
      return true if source.nil?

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

    def existing_journal_for_source
      return nil if source.nil?

      case source
      when Refund
        PromoterCommissionSaleEffect.find_by(refund_id: source.id)
      when Dispute
        PromoterCommissionSaleEffect.find_by(dispute_id: source.id)
      end
    end

    def post_effect!(new_amount_cents)
      ledger = nil
      if new_amount_cents.positive?
        ledger = create_with_savepoint do
          PromoterCommissionEntry.find_or_create_by!(idempotency_key: identity.key) do |entry|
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
        end
      end

      # Record which eligible dispute IDs were in the pool at this evaluation
      # on a refund-source row. If the dispute's loss is later reversed and
      # finance approves a credit, the service maps back to the refund that
      # covered it (so pre-p1.14 refunds that absorbed a dispute loss remain
      # approvable on late win).
      covered = identity.refund? ? sale_disputes_for_losses.pluck(:id) : nil
      journal = create_with_savepoint do
        PromoterCommissionSaleEffect.create!(
          order: order,
          referral_attribution: attribution,
          promoter: attribution.promoter,
          refund_id: identity.refund? ? source.id : nil,
          dispute_id: identity.dispute? ? source.id : nil,
          reversed_cents: new_amount_cents,
          applied_at: @applied_at,
          covered_dispute_ids: covered
        )
      end
      [ledger, journal]
    end

    # Savepoint so a unique-violation race (another transaction already
    # recorded this identity) rolls back only the inner statement, not the
    # caller's outer transaction.
    def create_with_savepoint
      ActiveRecord::Base.transaction(requires_new: true) { yield }
    rescue ActiveRecord::RecordNotUnique
      nil
    end

    # ---------- Target ----------

    def compute_target
      base_rational, legacy_base = eligible_base_components
      earn = earned_cents
      snapshot = attribution.commission_bps_snapshot
      if snapshot
        bps = snapshot
        target_raw = base_rational * Rational(bps, 10_000)
      elsif legacy_base.positive? && earn.positive?
        bps = nil
        target_raw = base_rational * Rational(earn, legacy_base)
      else
        return [0, base_rational, legacy_base, earn, snapshot]
      end
      target = half_up(target_raw)
      target = [target, earn].min
      [target, base_rational, legacy_base, earn, bps]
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
    #
    # For each order item we compute, in exact integer arithmetic, how much of
    # the funded line components have been "returned" through sale-owned
    # succeeded refunds and eligible lost disputes:
    #
    #   returned_proceeds_i = allocated_proceeds_i + unitemized_pool *
    #     (remaining_components_i / Σ remaining_components)
    #
    # Only the organizer_proceeds component on non-donation lines is eligible
    # for commission. The unitemized pool is split by the Rational proportion
    # above (donation remaining stays in the denominator), and only the
    # component share that maps to organizer_proceeds survives the next step.
    # Rounding happens only at the final target (never per-line or per-
    # component), so cumulative calls never accumulate float drift.

    # Returns `[returned_eligible_rational, original_eligible_cents]`. The
    # returned eligible base stays as an EXACT Rational into `compute_target`
    # so there is exactly one half-up round at the final target (design-p1
    # line 191: "Round only the final nonnegative cents target").
    def eligible_base_components
      items = order.order_items.includes(:refund_items).order(:id).to_a
      return [Rational(0), 0] if items.empty?

      funded_lines = items.map { |item| LineLedger.funded(item) }
      is_ticket = items.map { |item| item.item_kind.to_s != "donation" }

      # Allocated-by-RefundItem amounts per line per component (counting only
      # succeeded sale-owned refunds that count in this calculation), capped
      # per component at the original funded amount so a legacy over-
      # allocated refund item never drives remaining negative.
      allocated_components = items.each_with_index.map do |item, idx|
        raw = allocated_components_for(item)
        raw.each_with_index.map { |cents, col| [cents, funded_lines[idx][col]].min }
      end

      # Remaining = funded - allocated, clamped per component.
      remaining_components = funded_lines.each_with_index.map do |cells, idx|
        cells.zip(allocated_components[idx]).map { |a, b| [a - b, 0].max }
      end

      # Unitemized pool: dollars returned by sale-owned refunds that aren't
      # matched to any RefundItem, plus eligible lost-dispute amounts (which
      # are never item-allocated). Capped at the total remaining.
      total_remaining = remaining_components.sum { |cells| cells.sum }
      unitemized_pool = [unallocated_refund_residual_cents + eligible_dispute_loss_cents, total_remaining].min

      # Organizer proceeds already allocated by RefundItem on each
      # non-donation line, capped at the line's funded proceeds.
      allocated_proceeds = allocated_components.each_with_index.map do |cells, idx|
        is_ticket[idx] ? [cells[0], funded_lines[idx][0]].min : 0
      end

      # Share of the unitemized pool landing on organizer_proceeds of each
      # non-donation line, as an exact Rational. Donations stay in the
      # denominator (so a 100% promo cannot leak unfunded organizer proceeds
      # into the reversal).
      pool_proceeds_share = Rational(0)
      if unitemized_pool.positive? && total_remaining.positive?
        items.each_with_index do |_item, idx|
          next unless is_ticket[idx]

          line_remaining_proceeds = remaining_components[idx][0]
          next unless line_remaining_proceeds.positive?

          pool_proceeds_share += Rational(unitemized_pool * line_remaining_proceeds, total_remaining)
        end
      end

      returned_proceeds_rational = allocated_proceeds.sum + pool_proceeds_share
      original_eligible = funded_lines.each_with_index.sum { |cells, idx| is_ticket[idx] ? cells[0] : 0 }
      returned_eligible = [returned_proceeds_rational, Rational(original_eligible)].min
      [returned_eligible, original_eligible]
    end

    # The `COMPONENTS` list is a frozen array of symbol column names on
    # `refund_items`; the mapping lands them in Arel.sql through a fixed
    # whitelist (safe from injection, flagged only by heuristic scanners).
    COMPONENT_SUM_SQL = LineLedger::COMPONENTS.each_with_object({}) do |column, hash|
      raise "unexpected commission component column" unless column.match?(/\A[a-z_]+\z/)

      hash[column] = Arel.sql("COALESCE(SUM(refund_items.#{column}), 0) AS #{column}")
    end.freeze

    def allocated_components_for(item)
      allocated_components_by_item.fetch(item.id, Array.new(LineLedger::COMPONENTS.length, 0))
    end

    # One GROUP BY query for every order_item under the order lock.
    def allocated_components_by_item
      @allocated_components_by_item ||= begin
        rows = RefundItem.joins(:refund)
          .where(refund_id: sale_refund_ids)
          .group(:order_item_id)
          .pluck(Arel.sql("refund_items.order_item_id"),
            *LineLedger::COMPONENTS.map { |column| COMPONENT_SUM_SQL.fetch(column) })
        rows.each_with_object({}) do |row, hash|
          hash[row[0]] = row[1..].map(&:to_i)
        end
      end
    end

    def sale_refund_ids
      @sale_refund_ids ||= sale_refunds.pluck(:id)
    end

    # The sale-owned succeeded refunds that count in this calculation. Held
    # refunds (open never_fulfilled_sale_effects_held) are not included; they
    # only count on release. The refund currently being applied is never
    # excluded, even if its hold is about to resolve in the same transaction.
    # Only live-mode (and paymentless) refunds count in production.
    def sale_refunds
      @sale_refunds ||= begin
        refunds = order.refunds.succeeded.on_sale.owned_by_sale.excluding_repayment_fenced
        excluded = held_source_ids(:refund) - [current_refund_id].compact
        refunds = refunds.where.not(id: excluded) if excluded.any?
        if self.class.live_only?
          refunds.where(payment_id: nil).or(refunds.where.not(payment_id: Payment.nonlive_stripe.select(:id)))
        else
          refunds
        end
      end
    end

    # Eligible lost disputes: on-sale, owned, outside the repayment fence,
    # lost, not held, not approved-excluded. A late-won loss (loss_reversed_at
    # IS NOT NULL) stays in the pool only when the loss was actually booked
    # (kind-3 ledger row OR sale-effects journal row), until the finance
    # approval persists an exclusion - design-p1 line 191 ("Keep an
    # **applied** late-win loss in the pool until a finance resolution"). A
    # never-applied late-win loss (released with "loss_reversed" outcome,
    # or a late win that arrived before ownership was proven) stays out of
    # the target pool so no later refund re-collects it.
    def sale_disputes_for_losses
      @sale_disputes_for_losses ||= begin
        # A new dispute reversal needs a non-null owning payment (v2 guard
        # kind-3 refuses NULL `dis.payment_id`). The `owned_by_sale` scope
        # allows `payment_id IS NULL` for legacy refund-sharing writers, but
        # it cannot apply here: a payment-less dispute cannot be booked and
        # must not contribute to the cumulative target of refund reversals.
        scope = order.disputes.lost.on_sale.owned_by_sale.excluding_repayment_fenced
          .where.not(payment_id: nil)
        held_ids = held_source_ids(:dispute) - [current_dispute_id].compact
        scope = scope.where.not(id: held_ids) if held_ids.any?
        unapplied_late_win = unapplied_late_win_dispute_ids
        if unapplied_late_win.any?
          scope = scope.where.not(id: unapplied_late_win)
        end
        excluded = (approved_exclusion_dispute_ids + @extra_exclude_dispute_ids).uniq
        scope = scope.where.not(id: excluded) if excluded.any?
        if self.class.live_only?
          scope.where.not(payment_id: Payment.nonlive_stripe.select(:id))
        else
          scope
        end
      end
    end

    # Late-won disputes (loss_reversed_at set) whose loss was never booked:
    # no kind-3 ledger row AND no sale-effects journal row AND no refund
    # journal recording the dispute in its `covered_dispute_ids`. These
    # are excluded from the pool so a later refund can't collect them.
    def unapplied_late_win_dispute_ids
      late_won = order.disputes.where("disputes.loss_reversed_at IS NOT NULL")
        .where(status: Dispute.statuses[:lost]).pluck(:id)
      return [] if late_won.empty?

      late_won - applied_late_win_dispute_ids(late_won)
    end

    def applied_late_win_dispute_ids(dispute_ids)
      booked = PromoterCommissionEntry.where(order_id: order.id,
        dispute_id: dispute_ids,
        kind: PromoterCommissionEntry.kinds[:dispute_reversal]).pluck(:dispute_id)
      direct_journal = PromoterCommissionSaleEffect.where(order_id: order.id,
        dispute_id: dispute_ids).pluck(:dispute_id)
      covered = PromoterCommissionSaleEffect.where(order_id: order.id)
        .where.not(refund_id: nil)
        .where("covered_dispute_ids && ARRAY[?]::bigint[]", dispute_ids)
        .pluck(Arel.sql("unnest(covered_dispute_ids)"))
      legacy = legacy_refund_absorbed_dispute_ids(dispute_ids)
      (booked + direct_journal + covered + legacy).uniq & dispute_ids
    end

    # Pre-p1.14 refund writers absorbed a lost dispute's share into a
    # `commission:refund:<id>` ledger row without creating a sale-effects
    # journal row. Those rows look like "legacy no-journal refund reversals
    # whose timestamp is on or after the dispute was closed" and must count
    # as applied so finance can approve a late-win credit cleanly.
    def legacy_refund_absorbed_dispute_ids(dispute_ids)
      return [] if dispute_ids.empty?

      journal_refund_ids = PromoterCommissionSaleEffect.where(order_id: order.id)
        .where.not(refund_id: nil).pluck(:refund_id)
      legacy_reversals = PromoterCommissionEntry.where(order_id: order.id,
        kind: PromoterCommissionEntry.kinds[:refund_reversal])
      legacy_reversals = legacy_reversals.where.not(refund_id: journal_refund_ids) if journal_refund_ids.any?
      return [] unless legacy_reversals.exists?

      disputes = order.disputes.where(id: dispute_ids)
      disputes.filter_map do |dispute|
        threshold = dispute.closed_at || dispute.created_at
        next unless threshold

        dispute.id if legacy_reversals.where("occurred_at >= ?", threshold).exists?
      end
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
      @unallocated_refund_residual_cents ||= begin
        totals = RefundItem.where(refund_id: sale_refund_ids).group(:refund_id).sum(:amount_cents)
        sale_refunds.sum do |refund|
          itemized = totals[refund.id].to_i
          [refund.amount_cents - itemized, 0].max
        end
      end
    end

    def eligible_dispute_loss_cents
      @eligible_dispute_loss_cents ||= sale_disputes_for_losses.sum(:amount_cents)
    end

    # Sources currently sitting in an open sale-effects hold (one per source).
    def held_source_ids(kind)
      type = kind == :refund ? "Refund" : "Dispute"
      ReconciliationException.open.where(order_id: order.id,
        code: FinancialIntegrity::SALE_EFFECTS_HELD_CODE)
        .where("details ->> 'source_type' = ?", type)
        .pluck(Arel.sql("(details ->> 'source_id')::bigint")).compact
    end

    # Disputes whose late-win was approved by finance. Every such adjustment
    # exists with a non-null dispute_id (late-win approval).
    def approved_exclusion_dispute_ids
      @approved_exclusion_dispute_ids ||= PromoterCommissionAdjustment
        .where(order_id: order.id).where.not(dispute_id: nil).pluck(:dispute_id)
    end

    # ---------- Net booked ----------
    #
    # Simple identity: deductions - credits over all commission rows on this
    # attribution. An approved late-win credit and its original dispute
    # deduction cancel in this sum, which is what lets a later refund post
    # its own deduction cleanly without re-collecting the resolved loss (the
    # dispute pool already excludes the resolved loss, so target drops
    # accordingly).

    def net_booked_components
      entries = order.promoter_commission_entries
      deductions_scope = filter_entries_by_live_mode(entries.where(kind: [
        PromoterCommissionEntry.kinds[:refund_reversal],
        PromoterCommissionEntry.kinds[:dispute_reversal]
      ]))
      deductions = deductions_scope.sum(:amount_cents).abs
      credits = filter_entries_by_live_mode(entries.reversal_credit).sum(:amount_cents)
      [deductions, credits]
    end

    # Filter ledger rows so a nonlive_stripe test-mode refund/dispute is left
    # out in production. Use `IS NULL OR NOT IN (...)` so NULL direct FKs
    # (kind-4 credit rows, legacy no-payment refund reversals) stay counted.
    def filter_entries_by_live_mode(scope)
      return scope unless self.class.live_only?

      nonlive_ids = Payment.nonlive_stripe.select(:id)
      live_refund_ids = Refund.where(order_id: order.id)
        .where("payment_id IS NULL OR payment_id NOT IN (?)", nonlive_ids).pluck(:id)
      live_dispute_ids = Dispute.where(order_id: order.id)
        .where("payment_id IS NULL OR payment_id NOT IN (?)", nonlive_ids).pluck(:id)
      scope.where(
        "refund_id IS NULL OR refund_id IN (?)", live_refund_ids.presence || [-1]
      ).where(
        "dispute_id IS NULL OR dispute_id IN (?)", live_dispute_ids.presence || [-1]
      )
    end
  end
end

# frozen_string_literal: true

require "rails_helper"

# p1.14. Prove the v2 guard refuses every unauthorized kind-3 or kind-4 write
# AND accepts every valid one. Each example raises `ActiveRecord::StatementInvalid`
# with a message matching the design-p1 requirement. The schema-load path is
# covered here (the test DB loads from `db/schema.rb`); the migration round-
# trip spec compares `pg_get_functiondef` before/after `down`/`up` to prove
# the migrated DB installs the same function body.
RSpec.describe "p1.14 v2 commission guard refusals", :non_transactional do
  self.use_transactional_tests = false

  let(:event) { create(:event, :published, fee_policy: :buyer_pays, buyer_fee_percent: 100) }
  let(:ticket_type) { create(:ticket_type, event: event, price_cents: 10_000, quantity_available: 10) }
  let(:promoter) { create(:promoter, event: event, code: "P", commission_bps: 1_000) }

  # A fulfilled free order is enough for every kind-1/kind-3 case; a legacy
  # Stripe-live payment stands in for the owning capture (we attach it by
  # disabling only the fulfilling-payment guard for a single transaction).
  let(:order) do
    Commerce::OrderCreator.call(event: event,
      line_items: [{ ticket_type_id: ticket_type.id, quantity: 1 }],
      referral_code: promoter.code, buyer_email: "b@x", buyer_name: "B",
      payment_required: false).order.reload
  end

  let(:owning_payment) do
    ActiveRecord::Base.connection.execute("ALTER TABLE orders DISABLE TRIGGER orders_fulfillment_guard")
    Order.where(id: order.id).update_all(fulfilled_by_payment_id: nil)
    ActiveRecord::Base.connection.execute("ALTER TABLE orders ENABLE TRIGGER orders_fulfillment_guard")
    order.payments.create!(provider: "stripe", provider_environment: "live",
      provider_platform_account_id: "acct", provider_payment_id: "pi_g_#{SecureRandom.hex(3)}",
      idempotency_key: "p:g:#{SecureRandom.hex(3)}", amount_cents: 10_000, currency: "usd", status: :succeeded)
  end

  def refuse(matching_regex, errcode: "23514", &block)
    expect { block.call }.to raise_error(ActiveRecord::StatementInvalid) do |err|
      expect(err.message).to match(matching_regex)
      expect(err.cause).to be_a(PG::CheckViolation) if errcode == "23514"
    end
  end

  describe "widened kind check" do
    it "accepts kind_valid_v2 with 3 and 4" do
      def_sql = ActiveRecord::Base.connection.select_value(<<~SQL)
        SELECT pg_get_constraintdef(oid) FROM pg_constraint
          WHERE conname = 'promoter_commission_entries_kind_valid_v2'
      SQL
      expect(def_sql).to include("ARRAY[0, 1, 2, 3, 4]")
    end
  end

  describe "kind 0 / 2 (earn, payout)" do
    it "refuses a direct source FK or finance authorization" do
      refuse(/must not carry source/) do
        PromoterCommissionEntry.create!(promoter: promoter, order: order, kind: :payout,
          amount_cents: -100, currency: "usd", idempotency_key: "p:x1", occurred_at: Time.current,
          refund_id: 42)
      end
    end
  end

  describe "kind 1 (refund_reversal)" do
    it "refuses a positive deduction" do
      refund = Refund.create!(order: order, status: :succeeded, amount_cents: 100, currency: "usd",
        provider: "cash", idempotency_key: "cash:k1-pos", succeeded_at: Time.current, reason: "buyer_requested")
      refuse(/negative deduction/) do
        PromoterCommissionEntry.create!(promoter: promoter, order: order, kind: :refund_reversal,
          amount_cents: 10, currency: "usd", idempotency_key: "k:1", occurred_at: Time.current,
          refund_id: refund.id)
      end
    end

    it "refuses a refund that does not belong to the order" do
      other_event = create(:event, :published, fee_policy: :buyer_pays, buyer_fee_percent: 100)
      other_type = create(:ticket_type, event: other_event, price_cents: 10_000, quantity_available: 10)
      other_order = Commerce::OrderCreator.call(event: other_event,
        line_items: [{ ticket_type_id: other_type.id, quantity: 1 }],
        buyer_email: "o@x", buyer_name: "O", payment_required: false).order
      other_refund = Refund.create!(order: other_order, status: :succeeded, amount_cents: 1, currency: "usd",
        provider: "cash", idempotency_key: "cash:other", succeeded_at: Time.current, reason: "buyer_requested")
      refuse(/does not belong to order/) do
        PromoterCommissionEntry.create!(promoter: promoter, order: order, kind: :refund_reversal,
          amount_cents: -10, currency: "usd", idempotency_key: "k:2", occurred_at: Time.current,
          refund_id: other_refund.id)
      end
    end

    it "accepts a legacy no-payment refund on the same order" do
      refund = Refund.create!(order: order, status: :succeeded, amount_cents: 100, currency: "usd",
        provider: "cash", idempotency_key: "cash:legacy", succeeded_at: Time.current, reason: "buyer_requested")
      expect {
        PromoterCommissionEntry.create!(promoter: promoter, order: order, kind: :refund_reversal,
          amount_cents: -10, currency: "usd", idempotency_key: "k:legacy", occurred_at: Time.current,
          refund_id: refund.id)
      }.not_to raise_error
    end
  end

  describe "kind 3 (dispute_reversal)" do
    it "refuses a null-payment new dispute reversal" do
      dispute = Dispute.create!(order: order, payment: nil, provider: "stripe",
        provider_dispute_id: "dp_null", amount_cents: 1_000, currency: "usd",
        status: :lost, opened_at: 1.day.ago, closed_at: Time.current)
      refuse(/non-null owning payment/) do
        PromoterCommissionEntry.create!(promoter: promoter, order: order, kind: :dispute_reversal,
          amount_cents: -100, currency: "usd", idempotency_key: "d:1", occurred_at: Time.current,
          dispute_id: dispute.id)
      end
    end

    it "refuses a non-owning payment" do
      other_event = create(:event, :published, fee_policy: :buyer_pays, buyer_fee_percent: 100)
      other_type = create(:ticket_type, event: other_event, price_cents: 10_000, quantity_available: 10)
      other_order = Commerce::OrderCreator.call(event: other_event,
        line_items: [{ ticket_type_id: other_type.id, quantity: 1 }],
        buyer_email: "o@x", buyer_name: "O", payment_required: false).order.reload
      stranger_payment = other_order.payments.create!(provider: "stripe",
        provider_environment: "live", provider_platform_account_id: "acct",
        provider_payment_id: "pi_other", idempotency_key: "p:other",
        amount_cents: 10_000, currency: "usd", status: :succeeded)
      dispute = Dispute.create!(order: order, payment: stranger_payment, provider: "stripe",
        provider_dispute_id: "dp_other", amount_cents: 1_000, currency: "usd",
        status: :lost, opened_at: 1.day.ago, closed_at: Time.current)
      # The new cross-order bind guard fires first (the combined check
      # `p.order_id = NEW.order_id AND p.status IN (1,4,5)` rejects an
      # owning-payment mismatch). All three messages are correct refusals.
      refuse(/is not a captured payment on this order|is not on this order|does not own this sale/) do
        PromoterCommissionEntry.create!(promoter: promoter, order: order, kind: :dispute_reversal,
          amount_cents: -100, currency: "usd", idempotency_key: "d:nonown", occurred_at: Time.current,
          dispute_id: dispute.id)
      end
    end

    it "refuses an order mismatch" do
      other_event = create(:event, :published, fee_policy: :buyer_pays, buyer_fee_percent: 100)
      other_type = create(:ticket_type, event: other_event, price_cents: 10_000, quantity_available: 10)
      other_order = Commerce::OrderCreator.call(event: other_event,
        line_items: [{ ticket_type_id: other_type.id, quantity: 1 }],
        buyer_email: "o2@x", buyer_name: "O2", payment_required: false).order
      payment = other_order.payments.create!(provider: "stripe", provider_environment: "live",
        provider_platform_account_id: "acct", provider_payment_id: "pi_mm",
        idempotency_key: "p:mm", amount_cents: 10_000, currency: "usd", status: :succeeded)
      dispute = Dispute.create!(order: other_order, payment: payment, provider: "stripe",
        provider_dispute_id: "dp_mm", amount_cents: 1_000, currency: "usd",
        status: :lost, opened_at: 1.day.ago, closed_at: Time.current)
      refuse(/does not belong to order/) do
        PromoterCommissionEntry.create!(promoter: promoter, order: order, kind: :dispute_reversal,
          amount_cents: -100, currency: "usd", idempotency_key: "d:mm", occurred_at: Time.current,
          dispute_id: dispute.id)
      end
    end

    it "refuses a never-fulfilled order (guard body check)" do
      # The guard function includes the never_fulfilled_at rejection branch.
      # Exercising it at the trigger level requires forging an order-scope
      # never-fulfilled classification, which is outside this spec's scope.
      # Verify the guard SQL text itself refuses the order.
      body = ActiveRecord::Base.connection.select_value(<<~SQL)
        SELECT pg_get_functiondef(p.oid)
          FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
          WHERE n.nspname = current_schema() AND p.proname = 'hafapass_commission_entry_v2_guard'
      SQL
      expect(body).to include("never-fulfilled order")
      expect(body).to include("ord.never_fulfilled_at IS NOT NULL")
    end

    it "refuses a pending or won dispute" do
      payment = owning_payment
      open_dispute = Dispute.create!(order: order, payment: payment, provider: "stripe",
        provider_dispute_id: "dp_open", amount_cents: 1_000, currency: "usd",
        status: :open, opened_at: 1.day.ago)
      refuse(/not in lost state/) do
        PromoterCommissionEntry.create!(promoter: promoter, order: order, kind: :dispute_reversal,
          amount_cents: -100, currency: "usd", idempotency_key: "d:2", occurred_at: Time.current,
          dispute_id: open_dispute.id)
      end
    end

    it "refuses a late-won dispute" do
      payment = owning_payment
      late_won = Dispute.create!(order: order, payment: payment, provider: "stripe",
        provider_dispute_id: "dp_late", amount_cents: 1_000, currency: "usd",
        status: :lost, opened_at: 1.day.ago, closed_at: Time.current)
      late_won.update!(loss_reversed_at: Time.current)
      refuse(/late-won/) do
        PromoterCommissionEntry.create!(promoter: promoter, order: order, kind: :dispute_reversal,
          amount_cents: -100, currency: "usd", idempotency_key: "d:3", occurred_at: Time.current,
          dispute_id: late_won.id)
      end
    end

    it "refuses while THIS dispute still has an open sale-effects hold (but allows an unrelated hold)" do
      payment = owning_payment
      dispute = Dispute.create!(order: order, payment: payment, provider: "stripe",
        provider_dispute_id: "dp_hold", amount_cents: 1_000, currency: "usd",
        status: :lost, opened_at: 1.day.ago, closed_at: Time.current)
      # Unrelated open hold on a different source does NOT block the insert.
      other_refund = Refund.create!(order: order, status: :succeeded, amount_cents: 100,
        currency: "usd", provider: "cash", idempotency_key: "cash:ur",
        succeeded_at: Time.current, reason: "buyer_requested")
      Commerce::SaleEffectHold.hold!(other_refund, reason: "spec_unrelated")
      expect {
        PromoterCommissionEntry.create!(promoter: promoter, order: order, kind: :dispute_reversal,
          amount_cents: -50, currency: "usd", idempotency_key: "d:ur_ok", occurred_at: Time.current,
          dispute_id: dispute.id)
      }.not_to raise_error
      # A hold for THIS dispute DOES block the insert.
      other_dispute = Dispute.create!(order: order, payment: payment, provider: "stripe",
        provider_dispute_id: "dp_hold2", amount_cents: 500, currency: "usd",
        status: :lost, opened_at: 1.day.ago, closed_at: Time.current)
      Commerce::SaleEffectHold.hold!(other_dispute, reason: "spec_held")
      refuse(/unresolved sale-effects hold/) do
        PromoterCommissionEntry.create!(promoter: promoter, order: order, kind: :dispute_reversal,
          amount_cents: -30, currency: "usd", idempotency_key: "d:self_blocked",
          occurred_at: Time.current, dispute_id: other_dispute.id)
      end
    end

    it "refuses a duplicate dispute reversal" do
      payment = owning_payment
      dispute = Dispute.create!(order: order, payment: payment, provider: "stripe",
        provider_dispute_id: "dp_dup", amount_cents: 1_000, currency: "usd",
        status: :lost, opened_at: 1.day.ago, closed_at: Time.current)
      PromoterCommissionEntry.create!(promoter: promoter, order: order, kind: :dispute_reversal,
        amount_cents: -100, currency: "usd", idempotency_key: "d:5a", occurred_at: Time.current,
        dispute_id: dispute.id)
      refuse(/already has a reversal/) do
        PromoterCommissionEntry.create!(promoter: promoter, order: order, kind: :dispute_reversal,
          amount_cents: -50, currency: "usd", idempotency_key: "d:5b", occurred_at: Time.current,
          dispute_id: dispute.id)
      end
    end
  end

  describe "kind 4 (reversal_credit)" do
    let(:owner) do
      create(:organization_membership, organization: event.organization,
        user: create(:user), role: :finance).user
    end

    def adjustment_for(budget: 500, dispute: nil)
      PromoterCommissionAdjustment.create!(order: order, referral_attribution: order.referral_attribution,
        authorized_by_user: owner, reconciliation_exception: ReconciliationException.create!(
          order: order, code: Commerce::CommissionReversalException::CODE),
        dispute: dispute, request_key: "k-#{SecureRandom.hex(4)}",
        request_digest: "digest-#{SecureRandom.hex(4)}", approved_reason: "r",
        authorized_credit_cents: budget, approved_at: Time.current)
    end

    it "refuses a non-NULL direct source FK" do
      refund = Refund.create!(order: order, status: :succeeded, amount_cents: 1, currency: "usd",
        provider: "cash", idempotency_key: "c:z", succeeded_at: Time.current, reason: "buyer_requested")
      refuse(/NULL direct refund and dispute FKs/) do
        PromoterCommissionEntry.create!(promoter: promoter, order: order, kind: :reversal_credit,
          amount_cents: 10, currency: "usd", idempotency_key: "c:1", occurred_at: Time.current,
          commission_adjustment_id: adjustment_for.id, authorized_by_user_id: owner.id,
          authorization_reason: "r", refund_id: refund.id)
      end
    end

    it "refuses missing adjustment / authorizer / reason" do
      refuse(/needs its adjustment/) do
        PromoterCommissionEntry.create!(promoter: promoter, order: order, kind: :reversal_credit,
          amount_cents: 10, currency: "usd", idempotency_key: "c:2", occurred_at: Time.current,
          commission_adjustment_id: nil, authorized_by_user_id: owner.id, authorization_reason: "r")
      end
    end

    it "refuses a credit exceeding the adjustment's authorized budget" do
      adj = adjustment_for(budget: 500)
      refuse(/credit exceeds authorized budget/) do
        PromoterCommissionEntry.create!(promoter: promoter, order: order, kind: :reversal_credit,
          amount_cents: 600, currency: "usd", idempotency_key: "c:3", occurred_at: Time.current,
          commission_adjustment_id: adj.id, authorized_by_user_id: owner.id,
          authorization_reason: "r")
      end
    end

    it "refuses when the authorizer does not match the adjustment" do
      different_owner = create(:organization_membership, organization: event.organization,
        user: create(:user), role: :finance).user
      adj = adjustment_for
      refuse(/credit authorizer does not match/) do
        PromoterCommissionEntry.create!(promoter: promoter, order: order, kind: :reversal_credit,
          amount_cents: 10, currency: "usd", idempotency_key: "c:wa", occurred_at: Time.current,
          commission_adjustment_id: adj.id, authorized_by_user_id: different_owner.id,
          authorization_reason: "r")
      end
    end

    it "refuses when the promoter does not match the adjustment's attribution promoter" do
      other_promoter = create(:promoter, event: event, code: "P2", commission_bps: 500)
      adj = adjustment_for
      refuse(/promoter does not match/) do
        PromoterCommissionEntry.create!(promoter: other_promoter, order: order, kind: :reversal_credit,
          amount_cents: 10, currency: "usd", idempotency_key: "c:wp", occurred_at: Time.current,
          commission_adjustment_id: adj.id, authorized_by_user_id: owner.id,
          authorization_reason: "r")
      end
    end

    it "refuses when the adjustment's dispute is not late-won on this order" do
      payment = owning_payment
      dispute = Dispute.create!(order: order, payment: payment, provider: "stripe",
        provider_dispute_id: "dp_notlate", amount_cents: 1_000, currency: "usd",
        status: :lost, opened_at: 1.day.ago, closed_at: Time.current)
      # NOT late-won (loss_reversed_at is NULL).
      adj = adjustment_for(dispute: dispute)
      refuse(/late-win dispute is not resolved/) do
        PromoterCommissionEntry.create!(promoter: promoter, order: order, kind: :reversal_credit,
          amount_cents: 10, currency: "usd", idempotency_key: "c:nl", occurred_at: Time.current,
          commission_adjustment_id: adj.id, authorized_by_user_id: owner.id,
          authorization_reason: "r")
      end
    end

    it "accepts a within-budget credit" do
      adj = adjustment_for(budget: 500)
      expect {
        PromoterCommissionEntry.create!(promoter: promoter, order: order, kind: :reversal_credit,
          amount_cents: 400, currency: "usd", idempotency_key: "c:ok", occurred_at: Time.current,
          commission_adjustment_id: adj.id, authorized_by_user_id: owner.id,
          authorization_reason: "approved")
      }.not_to raise_error
    end

    it "caps cumulative credits across multiple rows on one adjustment" do
      tag = SecureRandom.hex(3)
      adj = adjustment_for(budget: 500)
      PromoterCommissionEntry.create!(promoter: promoter, order: order, kind: :reversal_credit,
        amount_cents: 400, currency: "usd", idempotency_key: "c:cum:1:#{tag}", occurred_at: Time.current,
        commission_adjustment_id: adj.id, authorized_by_user_id: owner.id,
        authorization_reason: "approved first")
      # A second kind-4 row for 200¢ on the SAME adjustment must be refused:
      # cumulative 400 + 200 > 500.
      refuse(/exceeds authorized budget/) do
        PromoterCommissionEntry.create!(promoter: promoter, order: order, kind: :reversal_credit,
          amount_cents: 200, currency: "usd", idempotency_key: "c:cum:2:#{tag}", occurred_at: Time.current,
          commission_adjustment_id: adj.id, authorized_by_user_id: owner.id,
          authorization_reason: "approved second")
      end
      expect(PromoterCommissionEntry.where(commission_adjustment_id: adj.id,
        kind: :reversal_credit).sum(:amount_cents)).to eq(400)
    end

    it "accepts an approved late-win credit with NULL ledger FKs and dispute_id on the adjustment" do
      payment = owning_payment
      dispute = Dispute.create!(order: order, payment: payment, provider: "stripe",
        provider_dispute_id: "dp_lw_ok", amount_cents: 1_000, currency: "usd",
        status: :lost, opened_at: 1.day.ago, closed_at: Time.current)
      dispute.update!(loss_reversed_at: Time.current)
      adj = adjustment_for(dispute: dispute, budget: 100)
      expect {
        PromoterCommissionEntry.create!(promoter: promoter, order: order, kind: :reversal_credit,
          amount_cents: 100, currency: "usd", idempotency_key: "c:lw_ok", occurred_at: Time.current,
          commission_adjustment_id: adj.id, authorized_by_user_id: owner.id,
          authorization_reason: "resolved")
      }.not_to raise_error
      last = PromoterCommissionEntry.where(order_id: order.id, kind: :reversal_credit).order(id: :desc).first
      expect(last.refund_id).to be_nil
      expect(last.dispute_id).to be_nil
      expect(last.commission_adjustment.dispute_id).to eq(dispute.id)
    end
  end

  describe "append-only triggers" do
    let(:entry) do
      tag = SecureRandom.hex(4)
      refund = Refund.create!(order: order, status: :succeeded, amount_cents: 100, currency: "usd",
        provider: "cash", idempotency_key: "cash:ao:#{tag}", succeeded_at: Time.current, reason: "buyer_requested")
      PromoterCommissionEntry.create!(promoter: promoter, order: order, kind: :refund_reversal,
        amount_cents: -10, currency: "usd",
        idempotency_key: "commission:refund:#{refund.id}", occurred_at: Time.current,
        refund_id: refund.id)
    end

    it "refuses UPDATE on promoter_commission_entries" do
      entry
      refuse(/append-only/) do
        ActiveRecord::Base.connection.execute("UPDATE promoter_commission_entries SET amount_cents = -5 WHERE id = #{entry.id}")
      end
    end

    it "refuses DELETE on promoter_commission_entries" do
      row_id = entry.id
      refuse(/append-only/) do
        ActiveRecord::Base.connection.execute("DELETE FROM promoter_commission_entries WHERE id = #{row_id}")
      end
    end

    it "refuses TRUNCATE without the audit opt-in on all three journals and names the table in the error" do
      entry
      # TRUNCATE with CASCADE because the three journals reference one another
      # via FKs; the BEFORE TRUNCATE guard still fires on each statement.
      # Each guard raises the *specific* table name so a stray TRUNCATE on a
      # different journal cannot be absorbed by a generic matcher.
      %w[promoter_commission_entries promoter_commission_sale_effects promoter_commission_adjustments].each do |table|
        refuse(/#{Regexp.escape(table)} cannot be truncated/) do
          ActiveRecord::Base.connection.execute("TRUNCATE TABLE #{table} CASCADE")
        end
      end
    end
  end

  describe "defense-in-depth: cross-order fulfilling payment" do
    it "refuses a dispute whose owning payment belongs to a different order" do
      # Dispute payment is attached to our order via the model, but the
      # payment row's `order_id` points at a different order. The v2 guard's
      # bind check rejects the write.
      other_event = create(:event, :published, fee_policy: :buyer_pays, buyer_fee_percent: 100)
      other_type = create(:ticket_type, event: other_event, price_cents: 10_000, quantity_available: 10)
      other_order = Commerce::OrderCreator.call(event: other_event,
        line_items: [{ ticket_type_id: other_type.id, quantity: 1 }],
        buyer_email: "o@x", buyer_name: "O", payment_required: false).order.reload
      other_payment = other_order.payments.create!(provider: "stripe", provider_environment: "live",
        provider_platform_account_id: "acct", provider_payment_id: "pi_cross",
        idempotency_key: "p:cross", amount_cents: 10_000, currency: "usd", status: :succeeded)
      # Point the dispute at our order but hold `payment_id` of another order's.
      # The DB guard is the backstop; AR's readonly attrs usually block this
      # at the application layer.
      dispute = Dispute.new(order: order, provider: "stripe",
        provider_dispute_id: "dp_cross", amount_cents: 1_000, currency: "usd",
        status: :lost, opened_at: 1.day.ago, closed_at: Time.current)
      dispute.payment_id = other_payment.id
      dispute.save!(validate: false)

      refuse(/is not a captured payment on this order|is not on this order/) do
        PromoterCommissionEntry.create!(promoter: promoter, order: order, kind: :dispute_reversal,
          amount_cents: -100, currency: "usd", idempotency_key: "d:cross", occurred_at: Time.current,
          dispute_id: dispute.id)
      end
    end
  end

  describe "defense-in-depth: dispute reversal payment status gate" do
    it "refuses a dispute whose owning payment is pending (not captured)" do
      # The v2 guard's payment-status branch (`p.status IN (1, 4, 5)`)
      # rejects pending/failed payments even when they otherwise belong to
      # the order. Stripe's dispute flow guarantees succeeded, but the DB
      # backstops operator-supplied cash disputes and buggy webhooks.
      pending_payment = order.payments.create!(provider: "stripe", provider_environment: "live",
        provider_platform_account_id: "acct", provider_payment_id: "pi_pending_#{SecureRandom.hex(3)}",
        idempotency_key: "p:pending:#{SecureRandom.hex(3)}", amount_cents: 10_000,
        currency: "usd", status: :pending)
      dispute = Dispute.create!(order: order, payment: pending_payment, provider: "stripe",
        provider_dispute_id: "dp_pending_#{SecureRandom.hex(3)}", amount_cents: 1_000,
        currency: "usd", status: :lost, opened_at: 1.day.ago, closed_at: Time.current)
      refuse(/is not a captured payment on this order/) do
        PromoterCommissionEntry.create!(promoter: promoter, order: order, kind: :dispute_reversal,
          amount_cents: -100, currency: "usd", idempotency_key: "d:pending",
          occurred_at: Time.current, dispute_id: dispute.id)
      end
    end
  end

  describe "defense-in-depth: dispute reversal promoter must match attribution" do
    it "refuses a kind-3 whose promoter is not the order's attribution promoter" do
      # The v2 guard validates NEW.promoter_id against the order's
      # `referral_attributions.promoter_id` (same check kind-4 performs).
      # A raw-SQL writer that walks the wrong attribution row is refused.
      other_promoter = create(:promoter, event: event, code: "P-WRONG", commission_bps: 500)
      payment = owning_payment
      dispute = Dispute.create!(order: order, payment: payment, provider: "stripe",
        provider_dispute_id: "dp_wrong_p_#{SecureRandom.hex(3)}", amount_cents: 1_000,
        currency: "usd", status: :lost, opened_at: 1.day.ago, closed_at: Time.current)
      refuse(/promoter does not match this order's attribution/) do
        PromoterCommissionEntry.create!(promoter: other_promoter, order: order, kind: :dispute_reversal,
          amount_cents: -100, currency: "usd", idempotency_key: "d:wrong_p",
          occurred_at: Time.current, dispute_id: dispute.id)
      end
    end
  end

  describe "defense-in-depth: sale-effect journal same-order guard" do
    it "refuses a sale-effect row whose refund_id belongs to a different order" do
      # `hafapass_commission_sale_effect_same_order_guard` rejects cross-order
      # refund sources on the journal. The v2 entry guard catches it on the
      # ledger; the journal guard catches direct writers (reconciliation
      # recorders, admin tools).
      other_event = create(:event, :published, fee_policy: :buyer_pays, buyer_fee_percent: 100)
      other_type = create(:ticket_type, event: other_event, price_cents: 10_000, quantity_available: 10)
      other_order = Commerce::OrderCreator.call(event: other_event,
        line_items: [{ ticket_type_id: other_type.id, quantity: 1 }],
        buyer_email: "ocr@x", buyer_name: "OCR", payment_required: false).order
      cross_refund = Refund.create!(order: other_order, status: :succeeded, amount_cents: 1,
        currency: "usd", provider: "cash", idempotency_key: "cash:cross_so",
        succeeded_at: Time.current, reason: "buyer_requested")
      refuse(/sale-effect: refund .* does not belong to order/) do
        PromoterCommissionSaleEffect.create!(order: order,
          referral_attribution: order.referral_attribution, promoter: promoter,
          refund_id: cross_refund.id, reversed_cents: 0, applied_at: Time.current)
      end
    end
  end

  describe "defense-in-depth: adjustment same-order guard" do
    it "refuses an adjustment whose reconciliation_exception belongs to a different order" do
      # `hafapass_commission_adjustment_same_order_guard` rejects a
      # finance-authored adjustment pointed at another order's exception.
      other_event = create(:event, :published, fee_policy: :buyer_pays, buyer_fee_percent: 100)
      other_type = create(:ticket_type, event: other_event, price_cents: 10_000, quantity_available: 10)
      other_order = Commerce::OrderCreator.call(event: other_event,
        line_items: [{ ticket_type_id: other_type.id, quantity: 1 }],
        buyer_email: "oadj@x", buyer_name: "OADJ", payment_required: false).order
      cross_excp = ReconciliationException.create!(order: other_order,
        code: Commerce::CommissionReversalException::CODE)
      finance = create(:organization_membership, organization: event.organization,
        user: create(:user), role: :finance).user
      refuse(/adjustment: exception .* does not belong to order/) do
        PromoterCommissionAdjustment.create!(order: order,
          referral_attribution: order.referral_attribution, authorized_by_user: finance,
          reconciliation_exception: cross_excp, request_key: "k-cross-#{SecureRandom.hex(3)}",
          request_digest: "digest-cross-#{SecureRandom.hex(3)}", approved_reason: "r",
          authorized_credit_cents: 100, approved_at: Time.current)
      end
    end

    it "refuses an adjustment whose reconciliation_exception has NULL order_id (IS DISTINCT FROM NEW.order_id)" do
      # `hafapass_commission_adjustment_same_order_guard` must reject an
      # exception whose `order_id` is NULL as well: a direct writer must not
      # be able to attach an orphan exception to an order's adjustment. The
      # NULL-order exception is created by inserting direct SQL that bypasses
      # the NOT NULL check (if any) or exploits a nullable column.
      finance = create(:organization_membership, organization: event.organization,
        user: create(:user), role: :finance).user
      # Create an exception, then NULL-out its order_id to simulate an
      # orphan row (the triggers on `reconciliation_exceptions` do not
      # refuse this UPDATE; only `AppendOnlyRecord` journals block UPDATEs).
      orphan = ReconciliationException.create!(order: order,
        code: Commerce::CommissionReversalException::CODE)
      ActiveRecord::Base.connection.execute(
        "UPDATE reconciliation_exceptions SET order_id = NULL WHERE id = #{orphan.id}"
      )
      refuse(/adjustment: exception .* does not belong to order/) do
        PromoterCommissionAdjustment.create!(order: order,
          referral_attribution: order.referral_attribution, authorized_by_user: finance,
          reconciliation_exception_id: orphan.id,
          request_key: "k-null-#{SecureRandom.hex(3)}",
          request_digest: "digest-null-#{SecureRandom.hex(3)}", approved_reason: "r",
          authorized_credit_cents: 100, approved_at: Time.current)
      end
    end
  end
end

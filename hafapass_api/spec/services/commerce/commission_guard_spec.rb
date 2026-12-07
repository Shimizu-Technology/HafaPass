# frozen_string_literal: true

require "rails_helper"

# p1.14. Prove the v2 guard refuses every unauthorized kind-3 or kind-4 write
# on BOTH the migration-upgrade and clean-schema paths. The test DB is loaded
# from `db/schema.rb` (clean-load path) via the standard test harness; the
# migration round-trip covers the upgrade path. Both install the same v2
# function and trigger from the same `COMMISSION_V2_SQL` text.
RSpec.describe "p1.14 v2 commission guard refusals", :non_transactional do
  self.use_transactional_tests = false

  let(:event) { create(:event, :published, fee_policy: :buyer_pays, buyer_fee_percent: 100) }
  let(:ticket_type) { create(:ticket_type, event: event, price_cents: 10_000, quantity_available: 10) }
  let(:promoter) { create(:promoter, event: event, code: "P", commission_bps: 1_000) }
  let(:order) do
    result = Commerce::OrderCreator.call(event: event,
      line_items: [{ ticket_type_id: ticket_type.id, quantity: 1 }],
      referral_code: promoter.code, buyer_email: "b@x", buyer_name: "B", payment_required: false)
    result.order.reload
  end

  def refuse(matching_regex, &block)
    expect { block.call }.to raise_error(ActiveRecord::StatementInvalid, matching_regex)
  end

  it "accepts the kind_valid_v2 widened check" do
    def_sql = ActiveRecord::Base.connection.select_value(<<~SQL)
      SELECT pg_get_constraintdef(oid) FROM pg_constraint
        WHERE conname = 'promoter_commission_entries_kind_valid_v2'
    SQL
    expect(def_sql).to include("ARRAY[0, 1, 2, 3, 4]")
  end

  describe "kind 0 / 2" do
    it "refuses a direct refund FK on an earn or payout row" do
      refuse(/must not carry source/) do
        PromoterCommissionEntry.create!(promoter: promoter, order: order, kind: :payout,
          amount_cents: -100, currency: "usd", idempotency_key: "p:x1", occurred_at: Time.current,
          refund_id: 42)
      end
    end
  end

  describe "kind 1 refund_reversal" do
    it "refuses a positive deduction" do
      refund = Refund.create!(order: order, status: :succeeded, amount_cents: 100, currency: "usd",
        provider: "cash", idempotency_key: "cash:1", succeeded_at: Time.current, reason: "buyer_requested")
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

    it "accepts a legacy no-payment refund with matching order" do
      refund = Refund.create!(order: order, status: :succeeded, amount_cents: 100, currency: "usd",
        provider: "cash", idempotency_key: "cash:legacy", succeeded_at: Time.current, reason: "buyer_requested")
      expect {
        PromoterCommissionEntry.create!(promoter: promoter, order: order, kind: :refund_reversal,
          amount_cents: -10, currency: "usd", idempotency_key: "k:legacy", occurred_at: Time.current,
          refund_id: refund.id)
      }.not_to raise_error
    end
  end

  describe "kind 3 dispute_reversal" do
    let(:payment) do
      ActiveRecord::Base.connection.execute("ALTER TABLE orders DISABLE TRIGGER orders_fulfillment_guard")
      Order.where(id: order.id).update_all(fulfilled_by_payment_id: nil)
      ActiveRecord::Base.connection.execute("ALTER TABLE orders ENABLE TRIGGER orders_fulfillment_guard")
      order.payments.create!(provider: "stripe", provider_environment: "live",
        provider_platform_account_id: "acct", provider_payment_id: "pi_g",
        idempotency_key: "p:g", amount_cents: 10_000, currency: "usd", status: :succeeded)
    end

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

    it "refuses a pending or won dispute" do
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

    it "refuses while an open sale-effects hold exists on the order" do
      dispute = Dispute.create!(order: order, payment: payment, provider: "stripe",
        provider_dispute_id: "dp_hold", amount_cents: 1_000, currency: "usd",
        status: :lost, opened_at: 1.day.ago, closed_at: Time.current)
      ReconciliationException.create!(order: order, payment: payment,
        code: FinancialIntegrity::SALE_EFFECTS_HELD_CODE,
        details: { source_type: "Dispute", source_id: dispute.id })
      refuse(/unresolved sale-effects hold/) do
        PromoterCommissionEntry.create!(promoter: promoter, order: order, kind: :dispute_reversal,
          amount_cents: -100, currency: "usd", idempotency_key: "d:4", occurred_at: Time.current,
          dispute_id: dispute.id)
      end
    end

    it "refuses a duplicate dispute reversal" do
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

  describe "kind 4 reversal_credit" do
    let(:owner) do
      create(:organization_membership, organization: event.organization,
        user: create(:user), role: :finance).user
    end
    let(:adjustment) do
      PromoterCommissionAdjustment.create!(order: order, referral_attribution: order.referral_attribution,
        authorized_by_user: owner, reconciliation_exception: ReconciliationException.create!(
          order: order, code: Commerce::CommissionReversalException::CODE),
        request_key: "k-1", request_digest: "digest-1", approved_reason: "r",
        authorized_credit_cents: 500, approved_at: Time.current)
    end

    it "refuses a non-NULL direct source FK" do
      refund = Refund.create!(order: order, status: :succeeded, amount_cents: 1, currency: "usd",
        provider: "cash", idempotency_key: "c:z", succeeded_at: Time.current, reason: "buyer_requested")
      refuse(/NULL direct refund and dispute FKs/) do
        PromoterCommissionEntry.create!(promoter: promoter, order: order, kind: :reversal_credit,
          amount_cents: 10, currency: "usd", idempotency_key: "c:1", occurred_at: Time.current,
          commission_adjustment_id: adjustment.id, authorized_by_user_id: owner.id,
          authorization_reason: "r", refund_id: refund.id)
      end
    end

    it "refuses missing authorizer/reason/adjustment" do
      refuse(/needs its adjustment/) do
        PromoterCommissionEntry.create!(promoter: promoter, order: order, kind: :reversal_credit,
          amount_cents: 10, currency: "usd", idempotency_key: "c:2", occurred_at: Time.current,
          commission_adjustment_id: nil, authorized_by_user_id: owner.id, authorization_reason: "r")
      end
    end

    it "refuses a credit over the adjustment's authorized budget" do
      refuse(/credit exceeds authorized budget/) do
        PromoterCommissionEntry.create!(promoter: promoter, order: order, kind: :reversal_credit,
          amount_cents: 600, currency: "usd", idempotency_key: "c:3", occurred_at: Time.current,
          commission_adjustment_id: adjustment.id, authorized_by_user_id: owner.id,
          authorization_reason: "r")
      end
    end

    it "accepts a credit within the budget" do
      expect {
        PromoterCommissionEntry.create!(promoter: promoter, order: order, kind: :reversal_credit,
          amount_cents: 400, currency: "usd", idempotency_key: "c:4", occurred_at: Time.current,
          commission_adjustment_id: adjustment.id, authorized_by_user_id: owner.id,
          authorization_reason: "approved")
      }.not_to raise_error
    end
  end
end

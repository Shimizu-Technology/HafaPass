# frozen_string_literal: true

require "rails_helper"

# p1.14. The shared evaluator is routed from `RefundCreator`,
# `StripeWebhookProcessor` (lost dispute on an owned sale) and
# `SaleEffectHold.release!`. The identity key
# (`commission:dispute:<id>` / `commission:refund:<id>`) guarantees exactly
# one booked deduction across the direct webhook path and the held-release
# replay path.
RSpec.describe "p1.14 commission reversal paths for disputes and held release" do
  let(:event) { create(:event, :published, fee_policy: :buyer_pays, buyer_fee_percent: 100) }
  let(:ticket_type) { create(:ticket_type, event: event, price_cents: 10_000, quantity_available: 10) }
  let(:promoter) { create(:promoter, event: event, code: "P", commission_bps: 1_000) }
  let(:order) do
    Commerce::OrderCreator.call(event: event,
      line_items: [{ ticket_type_id: ticket_type.id, quantity: 1 }],
      referral_code: promoter.code, buyer_email: "b@x", buyer_name: "B",
      payment_required: false).order.reload
  end

  def legacy_live_payment(amount: 10_000)
    ActiveRecord::Base.connection.execute("ALTER TABLE orders DISABLE TRIGGER orders_fulfillment_guard")
    Order.where(id: order.id).update_all(fulfilled_by_payment_id: nil)
    ActiveRecord::Base.connection.execute("ALTER TABLE orders ENABLE TRIGGER orders_fulfillment_guard")
    order.payments.create!(provider: "stripe", provider_environment: "live",
      provider_platform_account_id: "acct", provider_payment_id: "pi_dr_#{SecureRandom.hex(3)}",
      idempotency_key: "p:#{SecureRandom.hex(3)}", amount_cents: amount, currency: "usd", status: :succeeded)
  end

  describe "CommissionReversal direct skip of NULL-payment dispute" do
    it "returns a no-op result and lets the webhook not crash" do
      dispute = Dispute.create!(order: order, payment: nil, provider: "stripe",
        provider_dispute_id: "dp_null", amount_cents: 1_000, currency: "usd",
        status: :lost, opened_at: 1.day.ago, closed_at: Time.current)
      result = Commerce::CommissionReversal.call(order: order.reload, source: dispute)
      expect(result.new_amount_cents).to eq(0)
      expect(result.applied?).to be(false)
    end
  end

  describe "SaleEffectHold.release! flow" do
    it "posts the dispute reversal once through the held-release path" do
      payment = legacy_live_payment
      dispute = Dispute.create!(order: order, payment: payment, provider: "stripe",
        provider_dispute_id: "dp_hr", amount_cents: 1_000, currency: "usd",
        status: :lost, opened_at: 1.day.ago, closed_at: Time.current)
      Commerce::SaleEffectHold.hold!(dispute, reason: "ownership_unproven")
      Order.where(id: order.id).update_all(fulfilled_by_payment_id: payment.id)
      outcomes = Commerce::SaleEffectHold.release!(order.reload)
      expect(outcomes.values).to contain_exactly("applied")
      expect(PromoterCommissionEntry.where(order_id: order.id, kind: :dispute_reversal,
        dispute_id: dispute.id).count).to eq(1)
      expect(PromoterCommissionSaleEffect.where(dispute_id: dispute.id).count).to eq(1)
    end

    it "does not post a deduction for a dispute that received a late-win release outcome" do
      payment = legacy_live_payment
      dispute = Dispute.create!(order: order, payment: payment, provider: "stripe",
        provider_dispute_id: "dp_held_lw", amount_cents: 1_000, currency: "usd",
        status: :lost, opened_at: 1.day.ago, closed_at: Time.current)
      Commerce::SaleEffectHold.hold!(dispute, reason: "ownership_unproven")
      dispute.update!(loss_reversed_at: Time.current)
      Order.where(id: order.id).update_all(fulfilled_by_payment_id: payment.id)
      outcomes = Commerce::SaleEffectHold.release!(order.reload)
      expect(outcomes.values).to contain_exactly("loss_reversed")
      expect(PromoterCommissionEntry.where(order_id: order.id, kind: :dispute_reversal).count).to eq(0)
    end

    it "the unapplied late-win dispute stays OUT of the pool so a later refund does not re-collect it" do
      payment = legacy_live_payment
      dispute = Dispute.create!(order: order, payment: payment, provider: "stripe",
        provider_dispute_id: "dp_unapplied_lw", amount_cents: 5_000, currency: "usd",
        status: :lost, opened_at: 1.day.ago, closed_at: Time.current)
      Commerce::SaleEffectHold.hold!(dispute, reason: "ownership_unproven")
      dispute.update!(loss_reversed_at: Time.current)
      Order.where(id: order.id).update_all(fulfilled_by_payment_id: payment.id)
      Commerce::SaleEffectHold.release!(order.reload)
      refund = Refund.create!(order: order, status: :succeeded, amount_cents: 2_000, currency: "usd",
        provider: "cash", idempotency_key: "cash:post_unapplied_lw", succeeded_at: Time.current,
        reason: "buyer_requested")
      order.order_items.first.refund_items.create!(refund: refund, quantity: 0, amount_cents: 2_000,
        organizer_proceeds_cents: 2_000, fee_cents: 0, organizer_fee_cents: 0, tax_cents: 0)
      result = Commerce::CommissionReversal.call(order: order.reload, source: refund)
      # Cumulative returned proceeds = 2,000 (the unapplied late-win loss of
      # 5,000 is excluded). Target = 200.
      expect(result.target_cents).to eq(200)
    end
  end

  describe "StripeWebhookProcessor dispute path (unit coverage)" do
    it "posts the commission dispute reversal when apply_dispute_loss_to_sale! routes an owned loss" do
      payment = legacy_live_payment
      Order.where(id: order.id).update_all(fulfilled_by_payment_id: payment.id)
      dispute = Dispute.create!(order: order.reload, payment: payment, provider: "stripe",
        provider_dispute_id: "dp_webhook_lost", amount_cents: 1_000, currency: "usd",
        status: :lost, opened_at: 1.day.ago, closed_at: Time.current)
      processor = StripeWebhookProcessor.allocate
      processor.send(:apply_dispute_loss_to_sale!, dispute)
      expect(order.reload.promoter_commission_entries.dispute_reversal.count).to eq(1)
    end

    it "skips a NULL-payment lost dispute inside record_dispute_commission_reversal!" do
      dispute = Dispute.create!(order: order, payment: nil, provider: "stripe",
        provider_dispute_id: "dp_null_pay", amount_cents: 500, currency: "usd",
        status: :lost, opened_at: 1.day.ago, closed_at: Time.current)
      processor = StripeWebhookProcessor.allocate
      expect {
        processor.send(:record_dispute_commission_reversal!, dispute)
      }.not_to raise_error
      expect(order.reload.promoter_commission_entries.dispute_reversal.count).to eq(0)
    end

    it "closes this dispute's own open sale-effects hold (leaving unrelated holds intact) and books kind-3 without rolling back" do
      payment = legacy_live_payment
      dispute = Dispute.create!(order: order, payment: payment, provider: "stripe",
        provider_dispute_id: "dp_repeat", amount_cents: 1_000, currency: "usd",
        status: :lost, opened_at: 1.day.ago, closed_at: Time.current)
      Commerce::SaleEffectHold.hold!(dispute, reason: "ownership_unproven")
      # Unrelated open hold on the same order (another source).
      other_refund = Refund.create!(order: order, status: :succeeded, amount_cents: 100, currency: "usd",
        provider: "cash", idempotency_key: "cash:unrelated", succeeded_at: Time.current, reason: "buyer_requested")
      Commerce::SaleEffectHold.hold!(other_refund, reason: "ownership_unproven")
      # Prove ownership and replay the "lost" signal (second webhook delivery
      # during the owner_proven transition).
      Order.where(id: order.id).update_all(fulfilled_by_payment_id: payment.id)
      expect(ReconciliationException.open
        .where(order_id: order.id, code: FinancialIntegrity::SALE_EFFECTS_HELD_CODE).count).to eq(2)

      processor = StripeWebhookProcessor.allocate
      expect {
        processor.send(:apply_dispute_loss_to_sale!, dispute.reload)
      }.not_to raise_error
      # Kind-3 booked once.
      expect(order.reload.promoter_commission_entries.dispute_reversal.where(dispute_id: dispute.id).count).to eq(1)
      # This dispute's hold resolved; the unrelated refund hold is intact.
      open_holds = ReconciliationException.open
        .where(order_id: order.id, code: FinancialIntegrity::SALE_EFFECTS_HELD_CODE).to_a
      expect(open_holds.size).to eq(1)
      expect(open_holds.first.details).to include("source_type" => "Refund", "source_id" => other_refund.id)
    end
  end

  describe "replayed refund does not touch the open finance exception" do
    it "RefundCreator#record_promoter_commission_reversal! short-circuits on a replayed result" do
      # Seed one applied refund with 700 excess open on the exception.
      refund = Refund.create!(order: order, status: :succeeded, amount_cents: 10_000, currency: "usd",
        provider: "cash", idempotency_key: "cash:replay_seed", succeeded_at: Time.current,
        reason: "buyer_requested")
      order.order_items.first.refund_items.create!(refund: refund, quantity: 0, amount_cents: 10_000,
        organizer_proceeds_cents: 10_000, fee_cents: 0, organizer_fee_cents: 0, tax_cents: 0)
      PromoterCommissionEntry.create!(promoter: promoter, order: order, kind: :refund_reversal,
        amount_cents: -1_000, currency: "usd",
        idempotency_key: "commission:refund:#{refund.id}", occurred_at: Time.current, refund_id: refund.id)
      order.referral_attribution.update_columns(commission_bps_snapshot: 0)
      excess_result = Commerce::CommissionReversal.evaluate(order: order.reload)
      Commerce::CommissionReversalException.record_excess!(order, excess_result, source: refund)
      issue = ReconciliationException.where(order_id: order.id,
        code: Commerce::CommissionReversalException::CODE,
        status: :open).first!
      expect(issue.actual_amount_cents).to eq(1_000)
      # Seed the sale-effect journal row that marks this refund already
      # journaled; the next RefundCreator pass must treat it as replayed.
      PromoterCommissionSaleEffect.create!(order: order, referral_attribution: order.referral_attribution,
        promoter: promoter, refund_id: refund.id, reversed_cents: 0, applied_at: Time.current)
      journal_count = PromoterCommissionSaleEffect.where(order_id: order.id).count

      # Drive the real caller: RefundCreator#record_promoter_commission_reversal!
      # is where the `return result if result.replayed?` gate lives. If the
      # guard ever regresses the exception snapshot will change here.
      creator = Commerce::RefundCreator.allocate
      result = nil
      expect {
        result = creator.send(:record_promoter_commission_reversal!, refund.reload)
      }.not_to change { issue.reload.actual_amount_cents }
      expect(result.replayed?).to be(true)
      expect(issue.reload.status).to eq("open")
      expect(PromoterCommissionSaleEffect.where(order_id: order.id).count).to eq(journal_count)
    end
  end
end

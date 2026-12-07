# frozen_string_literal: true

require "rails_helper"

# p1.14. The shared evaluator is routed from two places for disputes:
# `StripeWebhookProcessor` when the payment owns the sale at webhook time,
# and `SaleEffectHold.release!` when ownership is proven later. The identity
# key (`commission:dispute:<id>`) guarantees exactly one deduction across
# both paths.
RSpec.describe "p1.14 commission reversal paths for disputes" do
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

  it "skips a NULL-payment lost dispute instead of raising a guard violation" do
    dispute = Dispute.create!(order: order, payment: nil, provider: "stripe",
      provider_dispute_id: "dp_null", amount_cents: 1_000, currency: "usd",
      status: :lost, opened_at: 1.day.ago, closed_at: Time.current)
    result = Commerce::CommissionReversal.call(order: order.reload, source: dispute)
    expect(result.new_amount_cents).to eq(0)
    expect(result.applied?).to be(false)
  end

  it "posts the commission dispute reversal once through SaleEffectHold.release!" do
    payment = legacy_live_payment
    dispute = Dispute.create!(order: order, payment: payment, provider: "stripe",
      provider_dispute_id: "dp_hr", amount_cents: 1_000, currency: "usd",
      status: :lost, opened_at: 1.day.ago, closed_at: Time.current)
    hold = Commerce::SaleEffectHold.hold!(dispute, reason: "ownership_unproven")
    # Prove ownership: set fulfilled_by_payment_id now.
    Order.where(id: order.id).update_all(fulfilled_by_payment_id: payment.id)
    outcomes = Commerce::SaleEffectHold.release!(order.reload)
    expect(outcomes.values).to contain_exactly("applied")
    expect(PromoterCommissionEntry.where(order_id: order.id, kind: :dispute_reversal,
      dispute_id: dispute.id).count).to eq(1)
    # Idempotent: the journal keyed by the dispute cannot be recorded twice.
    expect(PromoterCommissionSaleEffect.where(dispute_id: dispute.id).count).to eq(1)
  end
end

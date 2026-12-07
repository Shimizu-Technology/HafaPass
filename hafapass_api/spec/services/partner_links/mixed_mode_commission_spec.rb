# frozen_string_literal: true

require "rails_helper"

# p1.14 + PR #403 carry-over. Production leaves `Payment.nonlive_stripe`
# (test-mode) refund/dispute entries out of both the shared commission
# reversal evaluator and `PartnerLinks::CommissionSummary`, so a test-mode
# refund on a mixed-mode sale never reduces live booked commission.
# Paymentless and non-production effects remain counted.
RSpec.describe "p1.14 mixed-mode commission accounting (production stub)" do
  let(:event) { create(:event, :published, fee_policy: :buyer_pays, buyer_fee_percent: 100) }
  let(:ticket_type) { create(:ticket_type, event: event, price_cents: 10_000, quantity_available: 10) }
  let(:promoter) { create(:promoter, event: event, code: "P", commission_bps: 1_000) }
  let(:order) do
    Commerce::OrderCreator.call(event: event,
      line_items: [{ ticket_type_id: ticket_type.id, quantity: 1 }],
      referral_code: promoter.code, buyer_email: "b@x", buyer_name: "B",
      payment_required: false).order.reload
  end

  # Materialize the order outside production, then stub production for the
  # evaluator/summary path that the carry-over spec is proving.
  before do
    order
    allow(Rails.env).to receive(:production?).and_return(true)
    allow(PartnerLinks::ReportService).to receive(:sales).and_return(ReferralAttribution.where(order_id: order.id))
  end

  it "excludes a nonlive_stripe test-mode refund from both the shared evaluator and the summary" do
    ActiveRecord::Base.connection.execute("ALTER TABLE orders DISABLE TRIGGER orders_fulfillment_guard")
    Order.where(id: order.id).update_all(fulfilled_by_payment_id: nil)
    ActiveRecord::Base.connection.execute("ALTER TABLE orders ENABLE TRIGGER orders_fulfillment_guard")
    live_payment = order.payments.create!(provider: "stripe", provider_environment: "live",
      provider_platform_account_id: "acct", provider_payment_id: "pi_live",
      idempotency_key: "p:live", amount_cents: 10_000, currency: "usd", status: :succeeded)
    test_payment = order.payments.create!(provider: "stripe", provider_environment: "test",
      provider_platform_account_id: "acct", provider_payment_id: "pi_test",
      idempotency_key: "p:test", amount_cents: 10_000, currency: "usd", status: :succeeded)

    # Live payment owns the sale.
    order.update!(fulfilled_by_payment_id: live_payment.id)

    # A test-mode refund on the non-owning test payment.
    test_refund = Refund.create!(order: order, payment: test_payment, status: :succeeded,
      amount_cents: 5_000, currency: "usd", provider: "stripe",
      provider_refund_id: "re_test", idempotency_key: "r:test",
      succeeded_at: Time.current, reason: "buyer_requested")
    expect(Payment.nonlive_stripe.pluck(:id)).to include(test_payment.id)

    result = Commerce::CommissionReversal.call(order: order.reload, source: test_refund)
    expect(result.new_amount_cents).to eq(0)
    expect(PromoterCommissionEntry.where(order_id: order.id).refund_reversal.count).to eq(0)

    summary = PartnerLinks::CommissionSummary.call(ReferralAttribution.where(order_id: order.id))
    expect(summary[promoter.id]).to include(
      refund_reversed_cents: 0, dispute_reversed_cents: 0, credited_cents: 0, net_reversed_cents: 0,
      booked_cents: 1_000
    )
  end

  it "counts paymentless (cash/manual) refunds in production" do
    cash_refund = Refund.create!(order: order, status: :succeeded, amount_cents: 5_000, currency: "usd",
      provider: "cash", idempotency_key: "cash:in_prod", succeeded_at: Time.current, reason: "buyer_requested")
    order.order_items.first.refund_items.create!(refund: cash_refund, quantity: 0, amount_cents: 5_000,
      organizer_proceeds_cents: 5_000, fee_cents: 0, organizer_fee_cents: 0, tax_cents: 0)
    result = Commerce::CommissionReversal.call(order: order.reload, source: cash_refund)
    expect(result.new_amount_cents).to eq(500)
    summary = PartnerLinks::CommissionSummary.call(ReferralAttribution.where(order_id: order.id))
    expect(summary[promoter.id][:refund_reversed_cents]).to eq(500)
  end
end

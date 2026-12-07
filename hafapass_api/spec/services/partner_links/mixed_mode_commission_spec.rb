# frozen_string_literal: true

require "rails_helper"

# p1.14 + PR #403 carry-over. Production leaves `Payment.nonlive_stripe`
# (test-mode) refund/dispute ledger rows out of BOTH the shared commission
# reversal evaluator and `PartnerLinks::CommissionSummary`, so a test-mode
# refund on a mixed-mode sale never reduces live booked commission.
# Paymentless and non-production effects stay counted.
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

  before do
    order
    allow(PartnerLinks::ReportService).to receive(:sales).and_return(ReferralAttribution.where(order_id: order.id))
  end

  it "filters a nonlive_stripe refund ledger row from the production summary (and counts it outside production)" do
    # Seed a legacy fulfilled sale with a real test-mode refund ledger row.
    ActiveRecord::Base.connection.execute("ALTER TABLE orders DISABLE TRIGGER orders_fulfillment_guard")
    Order.where(id: order.id).update_all(fulfilled_by_payment_id: nil)
    ActiveRecord::Base.connection.execute("ALTER TABLE orders ENABLE TRIGGER orders_fulfillment_guard")
    test_payment = order.payments.create!(provider: "stripe", provider_environment: "test",
      provider_platform_account_id: "acct", provider_payment_id: "pi_test",
      idempotency_key: "p:test", amount_cents: 10_000, currency: "usd", status: :succeeded)
    expect(Payment.nonlive_stripe.pluck(:id)).to include(test_payment.id)
    test_refund = Refund.create!(order: order, payment: test_payment, status: :succeeded,
      amount_cents: 1_000, currency: "usd", provider: "stripe",
      provider_refund_id: "re_test", idempotency_key: "r:test",
      succeeded_at: Time.current, reason: "buyer_requested")
    # Bypass the guard to seed a kind-1 row referencing a test-mode refund
    # (representing a legacy writer's bug that pre-dates p1.14).
    ActiveRecord::Base.connection.execute("ALTER TABLE promoter_commission_entries DISABLE TRIGGER promoter_commission_entries_v2_guard")
    PromoterCommissionEntry.create!(promoter: promoter, order: order, kind: :refund_reversal,
      amount_cents: -100, currency: "usd",
      idempotency_key: "commission:refund:#{test_refund.id}", occurred_at: Time.current,
      refund_id: test_refund.id)
    ActiveRecord::Base.connection.execute("ALTER TABLE promoter_commission_entries ENABLE TRIGGER promoter_commission_entries_v2_guard")

    # Outside production the test-mode row counts.
    summary_dev = PartnerLinks::CommissionSummary.call(ReferralAttribution.where(order_id: order.id))
    expect(summary_dev[promoter.id][:refund_reversed_cents]).to eq(100)
    expect(summary_dev[promoter.id][:booked_cents]).to eq(900)

    # In production the nonlive filter drops it.
    allow(Rails.env).to receive(:production?).and_return(true)
    summary_prod = PartnerLinks::CommissionSummary.call(ReferralAttribution.where(order_id: order.id))
    expect(summary_prod[promoter.id][:refund_reversed_cents]).to eq(0)
    expect(summary_prod[promoter.id][:booked_cents]).to eq(1_000)
  end

  it "counts paymentless (cash/manual) refunds in production through the shared evaluator" do
    allow(Rails.env).to receive(:production?).and_return(true)
    cash_refund = Refund.create!(order: order, status: :succeeded, amount_cents: 5_000, currency: "usd",
      provider: "cash", idempotency_key: "cash:in_prod", succeeded_at: Time.current, reason: "buyer_requested")
    order.order_items.first.refund_items.create!(refund: cash_refund, quantity: 0, amount_cents: 5_000,
      organizer_proceeds_cents: 5_000, fee_cents: 0, organizer_fee_cents: 0, tax_cents: 0)
    result = Commerce::CommissionReversal.call(order: order.reload, source: cash_refund)
    expect(result.new_amount_cents).to eq(500)
    summary = PartnerLinks::CommissionSummary.call(ReferralAttribution.where(order_id: order.id))
    expect(summary[promoter.id][:refund_reversed_cents]).to eq(500)
    expect(summary[promoter.id][:booked_cents]).to eq(500)
  end

  it "filters a nonlive_stripe dispute ledger row from production" do
    ActiveRecord::Base.connection.execute("ALTER TABLE orders DISABLE TRIGGER orders_fulfillment_guard")
    Order.where(id: order.id).update_all(fulfilled_by_payment_id: nil)
    ActiveRecord::Base.connection.execute("ALTER TABLE orders ENABLE TRIGGER orders_fulfillment_guard")
    test_payment = order.payments.create!(provider: "stripe", provider_environment: "test",
      provider_platform_account_id: "acct", provider_payment_id: "pi_test_d",
      idempotency_key: "p:test:d", amount_cents: 10_000, currency: "usd", status: :succeeded)
    dispute = Dispute.create!(order: order, payment: test_payment, provider: "stripe",
      provider_dispute_id: "dp_test", amount_cents: 500, currency: "usd",
      status: :lost, opened_at: 1.day.ago, closed_at: Time.current)
    ActiveRecord::Base.connection.execute("ALTER TABLE promoter_commission_entries DISABLE TRIGGER promoter_commission_entries_v2_guard")
    PromoterCommissionEntry.create!(promoter: promoter, order: order, kind: :dispute_reversal,
      amount_cents: -50, currency: "usd",
      idempotency_key: "commission:dispute:#{dispute.id}", occurred_at: Time.current,
      dispute_id: dispute.id)
    ActiveRecord::Base.connection.execute("ALTER TABLE promoter_commission_entries ENABLE TRIGGER promoter_commission_entries_v2_guard")

    allow(Rails.env).to receive(:production?).and_return(true)
    summary_prod = PartnerLinks::CommissionSummary.call(ReferralAttribution.where(order_id: order.id))
    expect(summary_prod[promoter.id][:dispute_reversed_cents]).to eq(0)
    expect(summary_prod[promoter.id][:booked_cents]).to eq(1_000)
  end
end

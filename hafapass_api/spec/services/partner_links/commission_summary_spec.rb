# frozen_string_literal: true

require "rails_helper"

# p1.14. `CommissionSummary` reads the ledger through the
# `promoter_commission_entries` kinds and the payment-mode filter, so a
# test-mode refund never reduces live booked commission in production. The
# organizer report, CSV and partner list all consume this one hash.
RSpec.describe PartnerLinks::CommissionSummary do
  let(:event) { create(:event, :published, fee_policy: :buyer_pays, buyer_fee_percent: 100) }
  let(:ticket_type) { create(:ticket_type, event: event, price_cents: 10_000, quantity_available: 10) }
  let(:promoter) { create(:promoter, event: event, code: "P", commission_bps: 1_000) }
  let(:order) do
    Commerce::OrderCreator.call(event: event,
      line_items: [{ ticket_type_id: ticket_type.id, quantity: 1 }],
      referral_code: promoter.code, buyer_email: "b@x", buyer_name: "B",
      payment_required: false).order.reload
  end

  it "exposes the full commission shape for a fresh sale" do
    attribs = ReferralAttribution.where(order_id: order.id)
    summary = described_class.call(attribs)
    expect(summary[promoter.id]).to include(
      earned_cents: 1_000,
      refund_reversed_cents: 0,
      dispute_reversed_cents: 0,
      credited_cents: 0,
      net_reversed_cents: 0,
      booked_cents: 1_000,
      paid_out_cents: 0,
      open_review_cents: 0
    )
  end

  it "subtracts refund reversals from booked through the guard-authorized writer" do
    refund = Refund.create!(order: order, status: :succeeded, amount_cents: 4_000, currency: "usd",
      provider: "cash", idempotency_key: "cash:ref", succeeded_at: Time.current, reason: "buyer_requested")
    refund.promoter_commission_entries.create!(promoter: promoter, order: order,
      kind: :refund_reversal, amount_cents: -400, currency: "usd",
      idempotency_key: "commission:refund:#{refund.id}", occurred_at: Time.current)
    summary = described_class.call(ReferralAttribution.where(order_id: order.id))
    expect(summary[promoter.id]).to include(
      refund_reversed_cents: 400, dispute_reversed_cents: 0, credited_cents: 0,
      net_reversed_cents: 400, booked_cents: 600
    )
  end

  it "sums dispute reversals alongside refund reversals - routed through the shared evaluator and the real guard" do
    # Use a legacy no-fulfilling-payment order so we can add a Stripe-owned
    # capture that the sale-owner function treats as owner.
    ActiveRecord::Base.connection.execute("ALTER TABLE orders DISABLE TRIGGER orders_fulfillment_guard")
    Order.where(id: order.id).update_all(fulfilled_by_payment_id: nil)
    ActiveRecord::Base.connection.execute("ALTER TABLE orders ENABLE TRIGGER orders_fulfillment_guard")
    payment = order.payments.create!(provider: "stripe", provider_environment: "live",
      provider_platform_account_id: "acct", provider_payment_id: "pi_test",
      idempotency_key: "p:1", amount_cents: 10_000, currency: "usd", status: :succeeded)
    dispute = Dispute.create!(order: order, payment: payment, provider: "stripe",
      provider_dispute_id: "dp_test", amount_cents: 3_000, currency: "usd",
      status: :lost, opened_at: 1.day.ago, closed_at: Time.current)
    result = Commerce::CommissionReversal.call(order: order.reload, source: dispute)
    # Dispute 3000 of 10600 funded (buyer fee 600): the organizer_proceeds
    # share prorates to 2830 rational, target = 283 cents.
    expect(result.new_amount_cents).to eq(283)
    summary = described_class.call(ReferralAttribution.where(order_id: order.id))
    expect(summary[promoter.id]).to include(
      refund_reversed_cents: 0, dispute_reversed_cents: 283, credited_cents: 0,
      net_reversed_cents: 283, booked_cents: 717
    )
  end
end

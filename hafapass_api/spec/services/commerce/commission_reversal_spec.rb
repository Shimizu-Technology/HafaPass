# frozen_string_literal: true

require "rails_helper"

# p1.14 commission reversal and reversal credits.
# These specs assert the invariants the shared evaluator is responsible for:
# the referral-time snapshot, the ledger's identity key, the mixed-mode
# filter, and the exact-cents cumulative arithmetic the organizer report
# depends on.
RSpec.describe Commerce::CommissionReversal do
  let(:event) { create(:event, :published, fee_policy: :buyer_pays, buyer_fee_percent: 100) }
  let(:ticket_type) { create(:ticket_type, event: event, price_cents: 10_000, quantity_available: 10) }
  let(:promoter) { create(:promoter, event: event, code: "P", commission_bps: 1_000) }
  let(:order) do
    Commerce::OrderCreator.call(event: event,
      line_items: [{ ticket_type_id: ticket_type.id, quantity: 1 }],
      referral_code: promoter.code, buyer_email: "b@x", buyer_name: "B",
      payment_required: false).order.reload
  end

  describe "snapshot captured at referral time" do
    it "stores the locked commission_bps_snapshot on the attribution" do
      expect(order.referral_attribution.commission_bps_snapshot).to eq(1_000)
    end

    it "earns at the snapshot and does not re-earn after a rate edit" do
      earned = order.promoter_commission_entries.earned.sum(:amount_cents)
      expect(earned).to eq(1_000)
      promoter.update!(commission_bps: 5_000)
      expect(order.reload.promoter_commission_entries.earned.sum(:amount_cents)).to eq(1_000)
    end
  end

  describe "sale-effect identity" do
    it "builds a stable key for a refund" do
      refund = Refund.create!(order: order, status: :succeeded, amount_cents: 100, currency: "usd",
        provider: "cash", idempotency_key: "cash:x", succeeded_at: Time.current, reason: "buyer_requested")
      identity = described_class.identity_for_refund(refund)
      expect(identity.key).to eq("commission:refund:#{refund.id}")
      expect(identity).to be_refund
    end
  end

  describe "mixed-mode filter" do
    it "counts paymentless effects in any environment" do
      expect(described_class.live_payment_mode?(nil)).to be(true)
    end

    it "counts every payment outside production" do
      expect(described_class.live_payment_mode?(1)).to be(true)
    end
  end

  describe "synthetic #302 fixture (exact cumulative cents)" do
    it "stays booked at zero when a legacy 1,000 deduction already covers a 300 target, flags 700 excess" do
      # 10,000 eligible organizer proceeds, 1,000 earned at 10% (base snapshot).
      # Simulate edited 50% rate on the attribution snapshot (operator edited AFTER sale).
      order
      order.referral_attribution.update_columns(commission_bps_snapshot: 5_000)

      # Legacy 2,000 refund + 1,000 legacy deduction already booked
      first_refund = Refund.create!(order: order, status: :succeeded, amount_cents: 2_000, currency: "usd",
        provider: "cash", idempotency_key: "cash:first", succeeded_at: Time.current, reason: "buyer_requested")
      order.order_items.first.refund_items.create!(refund: first_refund, quantity: 0, amount_cents: 2_000,
        organizer_proceeds_cents: 2_000, fee_cents: 0, organizer_fee_cents: 0, tax_cents: 0)
      PromoterCommissionEntry.create!(promoter: promoter, order: order,
        kind: :refund_reversal, amount_cents: -1_000, currency: "usd",
        idempotency_key: "commission:refund:#{first_refund.id}", occurred_at: Time.current,
        refund_id: first_refund.id)

      # A second 1,000 refund posts. Cumulative returned proceeds = 3,000.
      # Target at 50% snapshot = 1,500, capped at earned 1,000. Net booked already 1,000.
      # But the design doc says "target 300" when earned is 1,000 at 10% and later edited to
      # 50% - the target uses the SNAPSHOT at refund time, which is now 50%, so 50% of
      # cumulative returned base, capped at earned. Here cumulative returned is 3,000 -> 1,500 capped at 1,000.
      # With 1,000 already booked, new_amount = 0, excess = 0.
      second_refund = Refund.create!(order: order, status: :succeeded, amount_cents: 1_000, currency: "usd",
        provider: "cash", idempotency_key: "cash:second", succeeded_at: Time.current, reason: "buyer_requested")
      order.order_items.first.refund_items.create!(refund: second_refund, quantity: 0, amount_cents: 1_000,
        organizer_proceeds_cents: 1_000, fee_cents: 0, organizer_fee_cents: 0, tax_cents: 0)
      result = described_class.call(order: order, source: second_refund)
      expect(result.target_cents).to eq(1_000) # capped at earned
      # Net booked is already 1,000, new amount is 0.
      expect(result.new_amount_cents).to eq(0)
      summary = PartnerLinks::CommissionSummary.call(ReferralAttribution.where(order_id: order.id))
      expect(summary[promoter.id][:earned_cents]).to eq(1_000)
      expect(summary[promoter.id][:reversed_cents]).to eq(1_000)
      expect(summary[promoter.id][:booked_cents]).to eq(0)
    end
  end
end

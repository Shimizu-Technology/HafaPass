# frozen_string_literal: true

require "rails_helper"

# p1.14. Service-level invariants for `Commerce::CommissionCreditAuthorization`:
# post-lock permission recheck, idempotent replay, authorized budget cap,
# second-key behavior, and late-win approval with resolved-loss exclusion
# proving the original loss is preserved and NEVER re-collected on a later
# refund.
RSpec.describe Commerce::CommissionCreditAuthorization do
  let(:event) { create(:event, :published, fee_policy: :buyer_pays, buyer_fee_percent: 100) }
  let(:ticket_type) { create(:ticket_type, event: event, price_cents: 10_000, quantity_available: 10) }
  let(:promoter) { create(:promoter, event: event, code: "P", commission_bps: 1_000) }
  let(:order) do
    Commerce::OrderCreator.call(event: event,
      line_items: [{ ticket_type_id: ticket_type.id, quantity: 1 }],
      referral_code: promoter.code, buyer_email: "b@x", buyer_name: "B",
      payment_required: false).order.reload
  end
  let(:finance) do
    create(:organization_membership, organization: event.organization,
      user: create(:user), role: :finance).user
  end
  let(:marketer) do
    create(:organization_membership, organization: event.organization,
      user: create(:user), role: :marketer).user
  end

  def seed_over_reversal!
    refund = Refund.create!(order: order, status: :succeeded, amount_cents: 10_000, currency: "usd",
      provider: "cash", idempotency_key: "cash:seed", succeeded_at: Time.current, reason: "buyer_requested")
    order.order_items.first.refund_items.create!(refund: refund, quantity: 0, amount_cents: 10_000,
      organizer_proceeds_cents: 10_000, fee_cents: 0, organizer_fee_cents: 0, tax_cents: 0)
    PromoterCommissionEntry.create!(promoter: promoter, order: order,
      kind: :refund_reversal, amount_cents: -1_000, currency: "usd",
      idempotency_key: "commission:refund:#{refund.id}", occurred_at: Time.current,
      refund_id: refund.id)
    order.referral_attribution.update_columns(commission_bps_snapshot: 0)
    Commerce::CommissionReversalException.record_excess!(order,
      Commerce::CommissionReversal.evaluate(order: order), source: refund)
    refund
  end

  def owning_payment(amount: 10_000)
    ActiveRecord::Base.connection.execute("ALTER TABLE orders DISABLE TRIGGER orders_fulfillment_guard")
    Order.where(id: order.id).update_all(fulfilled_by_payment_id: nil)
    ActiveRecord::Base.connection.execute("ALTER TABLE orders ENABLE TRIGGER orders_fulfillment_guard")
    payment = order.payments.create!(provider: "stripe", provider_environment: "live",
      provider_platform_account_id: "acct", provider_payment_id: "pi_credit_#{SecureRandom.hex(3)}",
      idempotency_key: "p:credit:#{SecureRandom.hex(3)}", amount_cents: amount, currency: "usd", status: :succeeded)
    Order.where(id: order.id).update_all(fulfilled_by_payment_id: payment.id)
    payment
  end

  it "rejects a marketer under the sale lock" do
    seed_over_reversal!
    expect {
      described_class.call(order: order, actor: marketer, reason: "no",
        request_key: "k1", request_payload: { order_id: order.id })
    }.to raise_error(described_class::Forbidden)
  end

  it "refuses a zero-excess ordinary request with Invalid (no bogus adjustment/audit row)" do
    before = PromoterCommissionAdjustment.count
    expect {
      described_class.call(order: order, actor: finance, reason: "no excess",
        request_key: "no-ex", request_payload: { order_id: order.id, reason: "no excess" })
    }.to raise_error(described_class::Invalid, /no over-reversal/)
    expect(PromoterCommissionAdjustment.count).to eq(before)
    expect(ReconciliationException.where(code: Commerce::CommissionReversalException::CODE).count).to eq(0)
  end

  it "parses authorized_cents as a strict nonnegative integer" do
    seed_over_reversal!
    expect {
      described_class.call(order: order, actor: finance, reason: "r",
        request_key: "k2", request_payload: { order_id: order.id }, authorized_cents: "abc")
    }.to raise_error(described_class::Invalid)
    expect {
      described_class.call(order: order, actor: finance, reason: "r",
        request_key: "k3", request_payload: { order_id: order.id }, authorized_cents: 9_999)
    }.to raise_error(described_class::Invalid, /exceeds live cap/)
  end

  it "posts a credit capped at excess, is idempotent on replay, and conflicts on payload mismatch" do
    seed_over_reversal!
    first = described_class.call(order: order, actor: finance, reason: "approved",
      request_key: "ord-credit-1",
      request_payload: { order_id: order.id, reason: "approved" }, authorized_cents: 700)
    expect(first).to include(credit_posted_cents: 700, authorized_credit_cents: 700, replay: false)

    replay = described_class.call(order: order, actor: finance, reason: "approved",
      request_key: "ord-credit-1",
      request_payload: { order_id: order.id, reason: "approved" }, authorized_cents: 700)
    expect(replay).to include(replay: true)

    expect {
      described_class.call(order: order, actor: finance, reason: "different",
        request_key: "ord-credit-1",
        request_payload: { order_id: order.id, reason: "different" }, authorized_cents: 700)
    }.to raise_error(described_class::Conflict)
  end

  it "caps a second request_key against the remaining live excess" do
    seed_over_reversal!
    described_class.call(order: order, actor: finance, reason: "first",
      request_key: "k-a", request_payload: { order_id: order.id, reason: "first" }, authorized_cents: 700)
    # Live excess after the first credit is 300; the explicit authorized_cents
    # of 400 exceeds it, so the second call refuses with `exceeds live cap`.
    expect {
      described_class.call(order: order, actor: finance, reason: "first",
        request_key: "k-b", request_payload: { order_id: order.id, reason: "first" }, authorized_cents: 400)
    }.to raise_error(described_class::Invalid, /exceeds live cap/)
  end

  describe "late-win approval" do
    let!(:payment) { owning_payment }
    let!(:dispute) do
      Dispute.create!(order: order, payment: payment, provider: "stripe",
        provider_dispute_id: "dp_lw", amount_cents: 5_000, currency: "usd",
        status: :lost, opened_at: 1.day.ago, closed_at: Time.current)
    end

    def record_dispute_reversal!
      Commerce::CommissionReversal.call(order: order.reload, source: dispute.reload)
    end

    def mark_late_won_with_exception!
      dispute.update!(loss_reversed_at: Time.current)
      ReconciliationException.create!(order: order, payment: payment,
        code: "dispute_late_win",
        details: { dispute_id: dispute.id, provider_dispute_id: dispute.provider_dispute_id })
    end

    it "posts the full target_before - target_after reduction as a credit and preserves the original loss" do
      record_dispute_reversal!
      # Dispute 5,000 prorated over organizer + buyer fee (funded 10,000 + 600):
      # organizer share = 5,000 * 10,000 / 10,600 = ~4,717 cents; target = 472.
      booked_cents = order.promoter_commission_entries.dispute_reversal.sum(:amount_cents).abs
      expect(booked_cents).to be > 0
      mark_late_won_with_exception!

      result = described_class.call(order: order.reload, actor: finance, reason: "late-win",
        request_key: "lw-1", request_payload: { order_id: order.id, reason: "late-win" },
        dispute: dispute.reload)
      # Credit equals the reduction attributable to the exclusion, which also
      # equals the booked deduction (there's nothing else to reverse).
      expect(result[:credit_posted_cents]).to eq(booked_cents)
      expect(result[:authorized_credit_cents]).to eq(booked_cents)
      # The original dispute_reversal row stays booked as evidence.
      expect(order.promoter_commission_entries.dispute_reversal.count).to eq(1)
      # Booked balance returns to earned (1,000).
      summary = PartnerLinks::CommissionSummary.call(ReferralAttribution.where(order_id: order.id))
      expect(summary[promoter.id][:booked_cents]).to eq(1_000)
    end

    it "prevents a later refund from re-collecting the resolved late-win loss" do
      record_dispute_reversal!
      booked_cents = order.promoter_commission_entries.dispute_reversal.sum(:amount_cents).abs
      mark_late_won_with_exception!
      described_class.call(order: order.reload, actor: finance, reason: "late-win",
        request_key: "lw-2", request_payload: { order_id: order.id, reason: "late-win" },
        dispute: dispute.reload)
      # A later 2,000 refund lands on cumulative returned base = 2,000, target
      # at 10% = 200. Previously booked (deduction - credit) cancels, so new
      # 200 lands cleanly. The resolved loss is NOT re-collected.
      refund = Refund.create!(order: order, status: :succeeded, amount_cents: 2_000, currency: "usd",
        provider: "cash", idempotency_key: "cash:post_lw", succeeded_at: Time.current, reason: "buyer_requested")
      order.order_items.first.refund_items.create!(refund: refund, quantity: 0, amount_cents: 2_000,
        organizer_proceeds_cents: 2_000, fee_cents: 0, organizer_fee_cents: 0, tax_cents: 0)
      result = Commerce::CommissionReversal.call(order: order.reload, source: refund)
      expect(result.target_cents).to eq(200)
      expect(result.new_amount_cents).to eq(200)
      # Ensure the original booked loss stayed preserved.
      expect(order.promoter_commission_entries.dispute_reversal.sum(:amount_cents).abs).to eq(booked_cents)
    end

    it "409s a second approval on the same dispute" do
      record_dispute_reversal!
      mark_late_won_with_exception!
      described_class.call(order: order.reload, actor: finance, reason: "late-win",
        request_key: "lw-3", request_payload: { order_id: order.id, reason: "late-win" },
        dispute: dispute.reload)
      expect {
        described_class.call(order: order.reload, actor: finance, reason: "late-win-2",
          request_key: "lw-3-retry",
          request_payload: { order_id: order.id, reason: "late-win-2" },
          dispute: dispute.reload)
      }.to raise_error(described_class::Invalid, /review not open|already resolved/)
    end
  end
end

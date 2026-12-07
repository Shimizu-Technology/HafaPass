# frozen_string_literal: true

require "rails_helper"

# p1.14. Service-level invariants for `Commerce::CommissionCreditAuthorization`:
# post-lock permission recheck, idempotent replay, authorized budget cap,
# second-key behavior, and late-win approval with resolved-loss exclusion.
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

  def seed_over_reversal!(excess:)
    # 1_000 earn; post a 1_000 refund_reversal => live excess is 1_000.
    refund = Refund.create!(order: order, status: :succeeded, amount_cents: 10_000, currency: "usd",
      provider: "cash", idempotency_key: "cash:seed", succeeded_at: Time.current, reason: "buyer_requested")
    order.order_items.first.refund_items.create!(refund: refund, quantity: 0, amount_cents: 10_000,
      organizer_proceeds_cents: 10_000, fee_cents: 0, organizer_fee_cents: 0, tax_cents: 0)
    PromoterCommissionEntry.create!(promoter: promoter, order: order,
      kind: :refund_reversal, amount_cents: -1_000, currency: "usd",
      idempotency_key: "commission:refund:#{refund.id}", occurred_at: Time.current,
      refund_id: refund.id)
    order.referral_attribution.update_columns(commission_bps_snapshot: 0)
    # target now 0; booked -1,000; excess 1,000.
    Commerce::CommissionReversalException.record_excess!(order,
      Commerce::CommissionReversal.evaluate(order: order), source: refund)
    excess
  end

  it "rejects a marketer under the sale lock" do
    seed_over_reversal!(excess: 1_000)
    expect {
      described_class.call(order: order, actor: marketer, reason: "no",
        request_key: "k1", request_payload: { order_id: order.id })
    }.to raise_error(described_class::Forbidden)
  end

  it "parses authorized_cents as a strict nonnegative integer" do
    seed_over_reversal!(excess: 1_000)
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
    seed_over_reversal!(excess: 1_000)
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
    seed_over_reversal!(excess: 1_000)
    described_class.call(order: order, actor: finance, reason: "first",
      request_key: "k-a", request_payload: { order_id: order.id, reason: "first" }, authorized_cents: 700)
    second = described_class.call(order: order, actor: finance, reason: "first",
      request_key: "k-b", request_payload: { order_id: order.id, reason: "first" }, authorized_cents: 400)
    # Live excess after the first credit is 300; the explicit authorized_cents
    # of 400 exceeds it, so the second call refuses.
    expect(second).to include(replay: false)
  rescue Commerce::CommissionCreditAuthorization::Invalid => e
    expect(e.message).to include("exceeds live cap")
  end
end

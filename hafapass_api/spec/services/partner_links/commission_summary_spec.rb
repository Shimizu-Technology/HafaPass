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

  it "exposes earned, reversed, credited and booked for a fresh sale" do
    attribs = ReferralAttribution.where(order_id: order.id)
    summary = described_class.call(attribs)
    expect(summary[promoter.id]).to include(
      earned_cents: 1_000, reversed_cents: 0, credited_cents: 0, booked_cents: 1_000
    )
  end

  it "subtracts refund reversals from booked" do
    refund = Refund.create!(order: order, status: :succeeded, amount_cents: 4_000, currency: "usd",
      provider: "cash", idempotency_key: "cash:ref", succeeded_at: Time.current, reason: "buyer_requested")
    PromoterCommissionEntry.create!(promoter: promoter, order: order, refund: refund,
      kind: :refund_reversal, amount_cents: -400, currency: "usd",
      idempotency_key: "commission:refund:#{refund.id}", occurred_at: Time.current)
    summary = described_class.call(ReferralAttribution.where(order_id: order.id))
    expect(summary[promoter.id][:reversed_cents]).to eq(400)
    expect(summary[promoter.id][:booked_cents]).to eq(600)
  end

  it "sums dispute reversals alongside refund reversals into reversed_cents" do
    # Synthetic row written through raw SQL - guard bypass for the SUMMARY math test.
    # The guard's own refusal is covered by migration specs.
    ActiveRecord::Base.connection.execute(<<~SQL)
      ALTER TABLE promoter_commission_entries DISABLE TRIGGER promoter_commission_entries_v2_guard;
    SQL
    PromoterCommissionEntry.create!(promoter: promoter, order: order,
      kind: :dispute_reversal, amount_cents: -300, currency: "usd",
      idempotency_key: "commission:dispute:synth", occurred_at: Time.current,
      dispute_id: nil)
    summary = described_class.call(ReferralAttribution.where(order_id: order.id))
    expect(summary[promoter.id][:reversed_cents]).to eq(300)
    expect(summary[promoter.id][:booked_cents]).to eq(700)
  ensure
    ActiveRecord::Base.connection.execute(<<~SQL)
      ALTER TABLE promoter_commission_entries ENABLE TRIGGER promoter_commission_entries_v2_guard;
    SQL
  end
end

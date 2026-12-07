# frozen_string_literal: true

require "rails_helper"

# p1.14 commission reversal and reversal credits.
# These specs assert the invariants the shared evaluator is responsible for:
# the referral-time snapshot, the ledger's identity key, the mixed-mode
# filter, and - end-to-end - the exact-cents cumulative arithmetic of the
# Issue #302 synthetic fixture (10,000 eligible, 1,000 earn, 50% edited rate
# after sale, 1,000 legacy deduction on 2,000 refund, +1,000 refund target
# 300 / excess 700, credit 700, +1,000 refund + replay target 400 posts
# one 100 deduction, final booked 600 in report JSON and CSV).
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
    it "builds a stable key for a refund and a stable key for a dispute" do
      refund = Refund.create!(order: order, status: :succeeded, amount_cents: 100, currency: "usd",
        provider: "cash", idempotency_key: "cash:x", succeeded_at: Time.current, reason: "buyer_requested")
      expect(described_class.identity_for_refund(refund).key).to eq("commission:refund:#{refund.id}")
      dispute = Dispute.new(id: 42)
      expect(described_class.identity_for_dispute(dispute).key).to eq("commission:dispute:42")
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

  describe "Issue #302 synthetic fixture (exact cumulative cents)" do
    let(:owner) do
      create(:organization_membership, organization: event.organization,
        user: create(:user), role: :finance).user
    end

    def full_report_booked(promoter)
      summary = PartnerLinks::CommissionSummary.call(
        PartnerLinks::ReportService.sales(event)
      )
      summary.fetch(promoter.id)
    end

    # The issue's synthetic fixture: 10,000 eligible, 10% snapshot at sale
    # (1,000 earned), promoter rate later edited to 50% WITHOUT touching the
    # snapshot. A legacy over-reversal writer (pre-p1.14) used the edited
    # 50% rate and booked a 1,000 deduction on the first 2,000 refund. The
    # live writer uses the 10% snapshot, so the next 1,000 refund produces
    # target 300, booked 0, excess 700. Finance credits 700 once. A third
    # 1,000 refund brings cumulative returned to 4,000, target to 400, and
    # posts exactly one 100 deduction. Final booked is 600 in service, in
    # the organizer report JSON, and in the CSV.
    it "walks the full fixture end-to-end through the writer path" do
      order
      promoter.update!(commission_bps: 5_000)
      expect(order.referral_attribution.commission_bps_snapshot).to eq(1_000)

      first_refund = Refund.create!(order: order, status: :succeeded, amount_cents: 2_000, currency: "usd",
        provider: "cash", idempotency_key: "cash:first", succeeded_at: Time.current, reason: "buyer_requested")
      order.order_items.first.refund_items.create!(refund: first_refund, quantity: 0, amount_cents: 2_000,
        organizer_proceeds_cents: 2_000, fee_cents: 0, organizer_fee_cents: 0, tax_cents: 0)
      # Legacy writer had already posted 1,000 at 50% on the first refund.
      PromoterCommissionEntry.create!(promoter: promoter, order: order,
        kind: :refund_reversal, amount_cents: -1_000, currency: "usd",
        idempotency_key: "commission:refund:#{first_refund.id}", occurred_at: Time.current,
        refund_id: first_refund.id)

      # +1,000 refund: writer path targets 10% of cumulative returned proceeds
      # (3,000) = 300. Net booked is already 1,000, so excess = 700, no new
      # deduction is posted.
      second_refund = Refund.create!(order: order, status: :succeeded, amount_cents: 1_000, currency: "usd",
        provider: "cash", idempotency_key: "cash:second", succeeded_at: Time.current, reason: "buyer_requested")
      order.order_items.first.refund_items.create!(refund: second_refund, quantity: 0, amount_cents: 1_000,
        organizer_proceeds_cents: 1_000, fee_cents: 0, organizer_fee_cents: 0, tax_cents: 0)
      result_second = described_class.call(order: order, source: second_refund)
      expect(result_second.target_cents).to eq(300)
      expect(result_second.new_amount_cents).to eq(0)
      expect(result_second.excess_cents).to eq(700)
      # Booked balance stays at zero (earned 1000 - reversed 1000).
      expect(full_report_booked(promoter)[:booked_cents]).to eq(0)
      # Open review reflects the flagged excess.
      Commerce::CommissionReversalException.record_excess!(order, result_second, source: second_refund)
      expect(full_report_booked(promoter)[:open_review_cents]).to eq(700)

      # Finance credits 700 once via the real credit path under the sale lock.
      credit = Commerce::CommissionCreditAuthorization.call(
        order: order, actor: owner, reason: "rate-correction credit",
        request_key: "credit-1", request_payload: { order_id: order.id, reason: "rate-correction credit" },
        authorized_cents: 700
      )
      expect(credit[:credit_posted_cents]).to eq(700)
      # Booked now 700: earned 1000 - (1000 refund_reversed - 700 credit).
      expect(full_report_booked(promoter)[:booked_cents]).to eq(700)

      # Another +1,000 refund: cumulative 4,000 returned, target 400.
      # Net booked = 1000 - 700 = 300, so one 100 deduction lands.
      third_refund = Refund.create!(order: order, status: :succeeded, amount_cents: 1_000, currency: "usd",
        provider: "cash", idempotency_key: "cash:third", succeeded_at: Time.current, reason: "buyer_requested")
      order.order_items.first.refund_items.create!(refund: third_refund, quantity: 0, amount_cents: 1_000,
        organizer_proceeds_cents: 1_000, fee_cents: 0, organizer_fee_cents: 0, tax_cents: 0)
      result_third = described_class.call(order: order, source: third_refund)
      expect(result_third.target_cents).to eq(400)
      expect(result_third.new_amount_cents).to eq(100)

      # Replay is idempotent.
      expect { described_class.call(order: order, source: third_refund) }
        .not_to(change { PromoterCommissionEntry.count })
      expect(full_report_booked(promoter)[:booked_cents]).to eq(600)

      # Organizer report JSON + CSV reflect final booked 600.
      report = PartnerLinks::ReportService.new(event: event)
      json = report.as_json
      alpha = json[:partners].find { |row| row[:partner_id] == promoter.id }
      expect(alpha[:commission][:booked_cents]).to eq(600)
      expect(alpha[:commission][:credited_cents]).to eq(700)
      expect(alpha[:commission][:refund_reversed_cents] + alpha[:commission][:dispute_reversed_cents]).to eq(1_100)
      _header, rows = report.csv
      partner_row = rows.find { |row| row[0] == "Partner total" && row[2] == "P" }
      commission_columns = partner_row[-9..-2]
      expect(commission_columns).to eq(["10.00", "11.00", "0.00", "7.00", "4.00", "6.00", "0.00", "0.00"])
    end
  end

  describe "half-cent rounding boundary (B4)" do
    # Pinned terms: 5% + 100¢ platform fee split 40/60 with buyer paying 40%.
    # On a 100¢ ticket, funded line = [organizer 37, buyer fee 42, absorbed 63 capped
    # to 37 -> net -> organizer_fee_cents is clamped per LineLedger.funded. After
    # clamping, the funded components come out close to [37, 42, 63, 0]; the sum
    # that drives Rational prorating is 142. An 18¢ dispute prorates to
    # `18 * 37 / 142 = 666/142 = 4.690...¢` on organizer_proceeds. Single
    # final round yields `target = 10% * 666/142 ~= 0.469¢ -> half_up -> 0`.
    # Double rounding would floor to 5¢ then 10% -> 0.5¢ half_up -> 1¢.
    let(:event) { create(:event, :published, fee_policy: :split_fees, buyer_fee_percent: 40) }
    let(:ticket_type) { create(:ticket_type, event: event, price_cents: 100, quantity_available: 10) }
    let(:promoter) { create(:promoter, event: event, code: "Q", commission_bps: 1_000) }

    it "rounds only the final target: 18-cent dispute on 37+42+63 line targets 0 not 1" do
      pending_order = Commerce::OrderCreator.call(event: event,
        line_items: [{ ticket_type_id: ticket_type.id, quantity: 1 }],
        referral_code: promoter.code, buyer_email: "b@x", buyer_name: "B",
        payment_required: false).order.reload
      ActiveRecord::Base.connection.execute("ALTER TABLE orders DISABLE TRIGGER orders_fulfillment_guard")
      Order.where(id: pending_order.id).update_all(fulfilled_by_payment_id: nil)
      ActiveRecord::Base.connection.execute("ALTER TABLE orders ENABLE TRIGGER orders_fulfillment_guard")
      payment = pending_order.payments.create!(provider: "stripe", provider_environment: "live",
        provider_platform_account_id: "acct", provider_payment_id: "pi_boundary",
        idempotency_key: "p:boundary", amount_cents: 100, currency: "usd", status: :succeeded)
      Order.where(id: pending_order.id).update_all(fulfilled_by_payment_id: payment.id)
      dispute = Dispute.create!(order: pending_order, payment: payment, provider: "stripe",
        provider_dispute_id: "dp_boundary", amount_cents: 18, currency: "usd",
        status: :lost, opened_at: 1.day.ago, closed_at: Time.current)
      result = described_class.call(order: pending_order.reload, source: dispute)
      expect(result.earned_cents).to be_positive
      # Exact Rational base for a one-line order with (organizer=37, fee=42,
      # tax=0, absorbed=63 clamped to 37; see LineLedger.funded). The sum of
      # the four funded components is 142, and the dispute 18 prorates to
      # 18*37/142 on organizer proceeds.
      expect(result.eligible_base_rational).to eq(Rational(18 * 37, 142))
      expect(result.target_cents).to eq(0)
      expect(result.new_amount_cents).to eq(0)
    end
  end

  describe "snapshot immunity to pre-capture rate edit" do
    let(:event) { create(:event, :published, fee_policy: :buyer_pays, buyer_fee_percent: 100) }
    let(:ticket_type) { create(:ticket_type, event: event, price_cents: 10_000, quantity_available: 10) }
    let(:promoter) { create(:promoter, event: event, code: "PRE", commission_bps: 1_000) }

    it "earns at the sale-time snapshot even when the promoter rate changes between order creation and capture" do
      # A real pending order: payment_required creates a pending Payment row
      # and leaves the order unfulfilled. Commission earn runs at completion,
      # not at creation, so this exercises the actual pre-capture window.
      allow(StripeService).to receive(:payment_enabled?).and_return(true)
      allow(StripeService).to receive(:create_payment_intent)
        .and_return(OpenStruct.new(id: "pi_rate_edit_#{SecureRandom.hex(3)}",
          client_secret: "secret_#{SecureRandom.hex(3)}"))
      result = Commerce::OrderCreator.call(event: event,
        line_items: [{ ticket_type_id: ticket_type.id, quantity: 1 }],
        referral_code: promoter.code, buyer_email: "pre@x", buyer_name: "Pre",
        payment_required: true)
      pending_order = result.order.reload
      pending_payment = result.payment
      expect(pending_order).to be_pending
      expect(pending_order.referral_attribution.commission_bps_snapshot).to eq(1_000)
      expect(pending_order.promoter_commission_entries.earned.count).to eq(0)

      # Rate edit BEFORE capture. If we didn't snapshot, the earning that
      # runs at completion would read the new 5,000 bps rate. The snapshot
      # keeps it at 1,000 bps.
      promoter.update!(commission_bps: 5_000)
      Commerce::OrderLifecycle.complete!(pending_order, payment: pending_payment)

      earned = pending_order.reload.promoter_commission_entries.earned
      expect(earned.sum(:amount_cents)).to eq(1_000)
      expect(earned.count).to eq(1)
    end
  end

  describe "zero-delta applied movements" do
    it "writes a sale-effect journal row with reversed_cents 0 when target is already met" do
      order
      promoter.update!(commission_bps: 1_000)
      # A refund that would land past full coverage: no ledger row, but the
      # identity journal records the applied movement.
      refund = Refund.create!(order: order, status: :succeeded, amount_cents: 1, currency: "usd",
        provider: "cash", idempotency_key: "cash:zero", succeeded_at: Time.current, reason: "buyer_requested")
      PromoterCommissionEntry.create!(promoter: promoter, order: order,
        kind: :refund_reversal, amount_cents: -1_000, currency: "usd",
        idempotency_key: "commission:refund:seed", occurred_at: Time.current,
        refund_id: Refund.create!(order: order, status: :succeeded, amount_cents: 10_000, currency: "usd",
          provider: "cash", idempotency_key: "cash:seed", succeeded_at: Time.current,
          reason: "buyer_requested").id)
      result = described_class.call(order: order, source: refund)
      expect(result.new_amount_cents).to eq(0)
      expect(PromoterCommissionSaleEffect.find_by(refund_id: refund.id).reversed_cents).to eq(0)
    end
  end
end

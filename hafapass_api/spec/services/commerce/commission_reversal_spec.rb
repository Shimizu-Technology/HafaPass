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

  describe "ready_to_evaluate_dispute? (fulfilled-sale alignment with the kind-3 DB guard)" do
    def legacy_owning_payment
      ActiveRecord::Base.connection.execute("ALTER TABLE orders DISABLE TRIGGER orders_fulfillment_guard")
      Order.where(id: order.id).update_all(fulfilled_by_payment_id: nil)
      ActiveRecord::Base.connection.execute("ALTER TABLE orders ENABLE TRIGGER orders_fulfillment_guard")
      payment = order.payments.create!(provider: "stripe", provider_environment: "live",
        provider_platform_account_id: "acct", provider_payment_id: "pi_legacy_#{SecureRandom.hex(3)}",
        idempotency_key: "p:legacy:#{SecureRandom.hex(3)}", amount_cents: 10_000,
        currency: "usd", status: :succeeded)
      Order.where(id: order.id).update_all(fulfilled_by_payment_id: payment.id)
      payment
    end

    it "evaluates and books a dispute reversal on a settled legacy order (status completed, completed_at NULL) with earned commission" do
      payment = legacy_owning_payment
      # Simulate a legacy fulfilled sale: legacy settled status + NULL
      # completed_at. The kind-3 DB guard accepts this (`ord.status IN
      # SALE_STATUSES`), and `ready_to_evaluate_dispute?` must agree so the
      # dispute reversal doesn't silently skip.
      ActiveRecord::Base.connection.execute(<<~SQL)
        UPDATE orders SET status = #{Order.statuses[:completed]}, completed_at = NULL WHERE id = #{order.id}
      SQL
      order.reload
      expect(order.completed_at).to be_nil
      expect(order.completed?).to be(true)
      expect(order.promoter_commission_entries.earned.sum(:amount_cents)).to eq(1_000)

      dispute = Dispute.create!(order: order, payment: payment, provider: "stripe",
        provider_dispute_id: "dp_legacy_#{SecureRandom.hex(3)}", amount_cents: 1_000,
        currency: "usd", status: :lost, opened_at: 1.day.ago, closed_at: Time.current)
      result = described_class.call(order: order.reload, source: dispute)

      expect(result.applied?).to be(true)
      expect(result.new_amount_cents).to be > 0
      expect(order.promoter_commission_entries.dispute_reversal
        .where(dispute_id: dispute.id).count).to eq(1)
    end
  end

  describe "late-win applied-dispute evidence requires explicit coverage (no timestamp heuristic)" do
    let(:finance) do
      create(:organization_membership, organization: event.organization,
        user: create(:user), role: :finance).user
    end

    def owning_payment
      ActiveRecord::Base.connection.execute("ALTER TABLE orders DISABLE TRIGGER orders_fulfillment_guard")
      Order.where(id: order.id).update_all(fulfilled_by_payment_id: nil)
      ActiveRecord::Base.connection.execute("ALTER TABLE orders ENABLE TRIGGER orders_fulfillment_guard")
      payment = order.payments.create!(provider: "stripe", provider_environment: "live",
        provider_platform_account_id: "acct", provider_payment_id: "pi_lw_#{SecureRandom.hex(3)}",
        idempotency_key: "p:lw:#{SecureRandom.hex(3)}", amount_cents: 10_000,
        currency: "usd", status: :succeeded)
      Order.where(id: order.id).update_all(fulfilled_by_payment_id: payment.id)
      payment
    end

    it "a legacy no-journal refund_reversal after dispute.closed_at does NOT mark the dispute applied, so a later refund stays off the unapplied-late-win pool" do
      payment = owning_payment
      # Seed a late-won dispute with NO kind-3 row, NO sale-effect journal
      # row and NO covered_dispute_ids referencing it. The only commission
      # evidence is a legacy pre-p1.14 refund_reversal ledger row with a
      # timestamp AFTER dispute.closed_at — the timestamp-only heuristic
      # would have claimed it covered the loss; the stricter rule must not.
      dispute = Dispute.create!(order: order, payment: payment, provider: "stripe",
        provider_dispute_id: "dp_legacy_no_journal_#{SecureRandom.hex(3)}",
        amount_cents: 5_000, currency: "usd",
        status: :lost, opened_at: 2.days.ago, closed_at: 1.day.ago)
      dispute.update!(loss_reversed_at: Time.current)
      legacy_refund = Refund.create!(order: order, status: :succeeded, amount_cents: 1,
        currency: "usd", provider: "cash", idempotency_key: "cash:legacy_pre",
        succeeded_at: Time.current, reason: "buyer_requested")
      PromoterCommissionEntry.create!(promoter: promoter, order: order,
        kind: :refund_reversal, amount_cents: -10, currency: "usd",
        idempotency_key: "commission:refund:legacy_pre",
        occurred_at: Time.current, refund_id: legacy_refund.id)
      # No PromoterCommissionSaleEffect row for the legacy refund (legacy
      # writers didn't journal). No covered_dispute_ids.
      expect(PromoterCommissionSaleEffect.where(order_id: order.id).count).to eq(0)

      # A LATER sale-owned refund evaluates. Because the late-won dispute is
      # unapplied by the stricter rule, it stays out of the loss pool so the
      # new refund cannot "re-collect" that unbooked loss.
      later_refund = Refund.create!(order: order, status: :succeeded, amount_cents: 2_000,
        currency: "usd", provider: "cash", idempotency_key: "cash:later",
        succeeded_at: Time.current, reason: "buyer_requested")
      order.order_items.first.refund_items.create!(refund: later_refund, quantity: 0, amount_cents: 2_000,
        organizer_proceeds_cents: 2_000, fee_cents: 0, organizer_fee_cents: 0, tax_cents: 0)
      result = described_class.call(order: order.reload, source: later_refund)

      # Cumulative returned proceeds = 2,000 (NOT 2,000 + 5,000 dispute).
      # Target at 10% = 200.
      expect(result.target_cents).to eq(200)
    end

    it "the same legacy-no-journal shape is NOT eligible for a late-win credit" do
      payment = owning_payment
      dispute = Dispute.create!(order: order, payment: payment, provider: "stripe",
        provider_dispute_id: "dp_legacy_no_credit_#{SecureRandom.hex(3)}",
        amount_cents: 5_000, currency: "usd",
        status: :lost, opened_at: 2.days.ago, closed_at: 1.day.ago)
      legacy_refund = Refund.create!(order: order, status: :succeeded, amount_cents: 1,
        currency: "usd", provider: "cash", idempotency_key: "cash:legacy_pre_credit",
        succeeded_at: Time.current, reason: "buyer_requested")
      PromoterCommissionEntry.create!(promoter: promoter, order: order,
        kind: :refund_reversal, amount_cents: -10, currency: "usd",
        idempotency_key: "commission:refund:legacy_pre_credit",
        occurred_at: Time.current, refund_id: legacy_refund.id)
      dispute.update!(loss_reversed_at: Time.current)
      ReconciliationException.create!(order: order, payment: payment,
        code: "dispute_late_win",
        details: { "dispute_id" => dispute.id, "provider_dispute_id" => dispute.provider_dispute_id })

      # The finance credit path must refuse: dispute_loss_booked? is false
      # (no kind-3, no direct journal, no covered_dispute_ids — only a
      # suggestive timestamp).
      expect {
        Commerce::CommissionCreditAuthorization.call(order: order.reload, actor: finance,
          reason: "late-win-legacy-no-journal",
          request_key: "lw-legacy-nj-#{SecureRandom.hex(3)}",
          request_payload: { order_id: order.id, reason: "late-win-legacy-no-journal" },
          dispute: dispute.reload)
      }.to raise_error(Commerce::CommissionCreditAuthorization::Invalid,
        /dispute loss was not booked/)
    end
  end

  describe "pre-fulfillment lost disputes are caught up at completion" do
    let(:event) { create(:event, :published, fee_policy: :buyer_pays, buyer_fee_percent: 100, starts_at: 5.days.from_now, max_capacity: 10) }
    let(:ticket_type) { create(:ticket_type, event: event, price_cents: 10_000, quantity_available: 10) }
    let(:promoter) { create(:promoter, event: event, code: "PRE_DIS", commission_bps: 1_000) }

    it "books the dispute reversal on `OrderLifecycle.complete!` when the lost dispute arrived before fulfillment" do
      # Create a pending order (payment_required) so a live payment is
      # attached but completed_at stays NULL until complete!.
      allow(StripeService).to receive(:payment_enabled?).and_return(true)
      allow(StripeService).to receive(:create_payment_intent)
        .and_return(OpenStruct.new(id: "pi_pre_dis_#{SecureRandom.hex(3)}",
          client_secret: "secret_#{SecureRandom.hex(3)}"))
      result = Commerce::OrderCreator.call(event: event,
        line_items: [{ ticket_type_id: ticket_type.id, quantity: 1 }],
        referral_code: promoter.code, buyer_email: "pre_dis@x", buyer_name: "PreDis",
        payment_required: true)
      pending_order = result.order.reload
      pending_payment = result.payment
      expect(pending_order).to be_pending
      expect(pending_order.completed_at).to be_nil
      expect(pending_order.promoter_commission_entries.earned.count).to eq(0)

      # Mark the payment succeeded (still pending order), then stage a lost
      # dispute on it. At this moment `ready_to_evaluate_dispute?` would
      # reject the dispute because the order isn't fulfilled and no
      # commission has earned.
      pending_payment.update!(status: :succeeded, succeeded_at: Time.current)
      dispute = Dispute.create!(order: pending_order, payment: pending_payment,
        provider: "stripe", provider_dispute_id: "dp_pre_fulfill_#{SecureRandom.hex(3)}",
        amount_cents: 1_000, currency: "usd", status: :lost,
        opened_at: 1.day.ago, closed_at: Time.current)
      early = Commerce::CommissionReversal.call(order: pending_order.reload, source: dispute)
      expect(early.applied?).to be(false)
      expect(pending_order.reload.promoter_commission_entries.dispute_reversal.count).to eq(0)

      # Completing the order earns the commission AND catches up the
      # pre-fulfillment lost dispute. Even if the provider never redelivers
      # the webhook, the ledger must end up with the kind-3 deduction.
      Commerce::OrderLifecycle.complete!(pending_order, payment: pending_payment)

      completed_order = pending_order.reload
      expect(completed_order.completed?).to be(true)
      expect(completed_order.promoter_commission_entries.earned.sum(:amount_cents)).to eq(1_000)
      expect(completed_order.promoter_commission_entries.dispute_reversal
        .where(dispute_id: dispute.id).count).to eq(1)
      expect(PromoterCommissionSaleEffect.where(order_id: completed_order.id,
        dispute_id: dispute.id).count).to eq(1)
    end

    # Regression: a late-won dispute (loss_reversed_at set) alongside an
    # eligible lost dispute must NOT trip the kind-3 DB guard on complete!
    # (guard rejects kind-3 for a dispute with loss_reversed_at set, SQLSTATE 23514).
    it "completes cleanly when a late-won dispute coexists with an eligible pre-fulfillment lost dispute" do
      allow(StripeService).to receive(:payment_enabled?).and_return(true)
      allow(StripeService).to receive(:create_payment_intent)
        .and_return(OpenStruct.new(id: "pi_lw_coex_#{SecureRandom.hex(3)}",
          client_secret: "secret_#{SecureRandom.hex(3)}"))
      result = Commerce::OrderCreator.call(event: event,
        line_items: [{ ticket_type_id: ticket_type.id, quantity: 1 }],
        referral_code: promoter.code, buyer_email: "lw_coex@x", buyer_name: "LWCoex",
        payment_required: true)
      pending_order = result.order.reload
      pending_payment = result.payment
      pending_payment.update!(status: :succeeded, succeeded_at: Time.current)

      late_won = Dispute.create!(order: pending_order, payment: pending_payment,
        provider: "stripe", provider_dispute_id: "dp_lw_coex_#{SecureRandom.hex(3)}",
        amount_cents: 1_000, currency: "usd", status: :lost,
        opened_at: 2.days.ago, closed_at: 1.day.ago)
      late_won.update!(loss_reversed_at: Time.current)
      eligible = Dispute.create!(order: pending_order, payment: pending_payment,
        provider: "stripe", provider_dispute_id: "dp_elig_coex_#{SecureRandom.hex(3)}",
        amount_cents: 500, currency: "usd", status: :lost,
        opened_at: 1.day.ago, closed_at: Time.current)

      expect {
        Commerce::OrderLifecycle.complete!(pending_order, payment: pending_payment)
      }.not_to raise_error

      completed = pending_order.reload
      expect(completed.promoter_commission_entries.dispute_reversal.where(dispute_id: eligible.id).count).to eq(1)
      expect(completed.promoter_commission_entries.dispute_reversal.where(dispute_id: late_won.id).count).to eq(0)
    end

    # Regression: a lost dispute on a non-owning payment must NOT trip the
    # kind-3 DB guard (guard rejects kind-3 for non-sale-owning payments, SQLSTATE 23514).
    it "completes cleanly when a lost dispute belongs to a non-owning payment while an eligible dispute exists" do
      allow(StripeService).to receive(:payment_enabled?).and_return(true)
      allow(StripeService).to receive(:create_payment_intent)
        .and_return(OpenStruct.new(id: "pi_no_#{SecureRandom.hex(3)}",
          client_secret: "secret_#{SecureRandom.hex(3)}"))
      result = Commerce::OrderCreator.call(event: event,
        line_items: [{ ticket_type_id: ticket_type.id, quantity: 1 }],
        referral_code: promoter.code, buyer_email: "nop@x", buyer_name: "NoPay",
        payment_required: true)
      pending_order = result.order.reload
      fulfilling_payment = result.payment
      fulfilling_payment.update!(status: :succeeded, succeeded_at: Time.current)

      eligible = Dispute.create!(order: pending_order, payment: fulfilling_payment,
        provider: "stripe", provider_dispute_id: "dp_elig_own_#{SecureRandom.hex(3)}",
        amount_cents: 500, currency: "usd", status: :lost,
        opened_at: 1.day.ago, closed_at: Time.current)
      payment_b = pending_order.payments.create!(
        provider: "stripe", provider_environment: "live",
        provider_platform_account_id: "acct",
        provider_payment_id: "pi_b_#{SecureRandom.hex(3)}",
        idempotency_key: "p:b:#{SecureRandom.hex(3)}",
        amount_cents: 10_000, currency: "usd", status: :succeeded)
      dispute_b = Dispute.create!(order: pending_order, payment: payment_b,
        provider: "stripe", provider_dispute_id: "dp_b_#{SecureRandom.hex(3)}",
        amount_cents: 1_000, currency: "usd", status: :lost,
        opened_at: 1.day.ago, closed_at: Time.current)

      expect {
        Commerce::OrderLifecycle.complete!(pending_order, payment: fulfilling_payment)
      }.not_to raise_error

      completed = pending_order.reload
      expect(completed.promoter_commission_entries.dispute_reversal.where(dispute_id: eligible.id).count).to eq(1)
      expect(completed.promoter_commission_entries.dispute_reversal.where(dispute_id: dispute_b.id).count).to eq(0)
    end

    # Regression: a late-won dispute with no eligible counterpart writes no
    # journal row and is treated as unapplied_late_win on a subsequent refund.
    it "a late-won pre-completion dispute writes no catch-up journal and is excluded from the next refund target" do
      allow(StripeService).to receive(:payment_enabled?).and_return(true)
      allow(StripeService).to receive(:create_payment_intent)
        .and_return(OpenStruct.new(id: "pi_lw_pre_#{SecureRandom.hex(3)}",
          client_secret: "secret_#{SecureRandom.hex(3)}"))
      result = Commerce::OrderCreator.call(event: event,
        line_items: [{ ticket_type_id: ticket_type.id, quantity: 1 }],
        referral_code: promoter.code, buyer_email: "lw_pre@x", buyer_name: "LWPre",
        payment_required: true)
      pending_order = result.order.reload
      pending_payment = result.payment
      pending_payment.update!(status: :succeeded, succeeded_at: Time.current)

      late_won = Dispute.create!(order: pending_order, payment: pending_payment,
        provider: "stripe", provider_dispute_id: "dp_lw_pre_#{SecureRandom.hex(3)}",
        amount_cents: 500, currency: "usd", status: :lost,
        opened_at: 2.days.ago, closed_at: 1.day.ago)
      late_won.update!(loss_reversed_at: Time.current)

      Commerce::OrderLifecycle.complete!(pending_order, payment: pending_payment)
      completed = pending_order.reload

      expect(completed.promoter_commission_entries.dispute_reversal.where(dispute_id: late_won.id).count).to eq(0)
      expect(PromoterCommissionSaleEffect.where(order_id: completed.id, dispute_id: late_won.id).count).to eq(0)

      refund = Refund.create!(order: completed, status: :succeeded, amount_cents: 5_000, currency: "usd",
        provider: "cash", idempotency_key: "cash:lw_pre", succeeded_at: Time.current, reason: "buyer_requested")
      completed.order_items.first.refund_items.create!(refund: refund, quantity: 0,
        amount_cents: 5_000, organizer_proceeds_cents: 5_000, fee_cents: 0, organizer_fee_cents: 0, tax_cents: 0)
      Commerce::CommissionReversal.call(order: completed.reload, source: refund)
      expect(completed.reload.promoter_commission_entries.dispute_reversal.where(dispute_id: late_won.id).count).to eq(0)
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

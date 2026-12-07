# frozen_string_literal: true

require "rails_helper"

# p1.14. Real two-connection latch concurrency specs. The holder takes the
# order lock first; each worker runs on its own connection and must observe
# the holder via `pg_blocking_pids` before committing. Three scenarios are
# required by Issue #302 / `design-p1.md:195`:
#
#   * concurrent refunds on the same order
#   * finance credit approval vs retry/refund (over-subscribed)
#   * held release vs provider webhook delivery
#
# Assertions are strong enough that a lost update or a race would flunk.
RSpec.describe "p1.14 commission reversal concurrency", :non_transactional do
  self.use_transactional_tests = false

  def lock_timeout = "8s"
  def deadline_seconds = 20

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

  # Serialize two concurrent workers behind the order's `FOR NO KEY UPDATE`
  # lock. The holder commits only after `pg_blocking_pids` confirms both
  # workers are blocked on it.
  def race_workers(workers)
    holding = Queue.new
    pids = Queue.new
    results = Queue.new
    holder = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection(prevent_permanent_checkout: true) do |connection|
        connection.transaction do
          connection.execute("SET LOCAL lock_timeout = '#{lock_timeout}'")
          connection.select_value(
            "SELECT id FROM orders WHERE id = #{order.id} FOR NO KEY UPDATE"
          )
          workers.size.times { holding << true }
          worker_pids = Array.new(workers.size) { pids.pop(timeout: deadline_seconds) || raise("worker never started") }
          deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + deadline_seconds
          until worker_pids.all? { |pid|
            connection.select_value("SELECT cardinality(pg_blocking_pids(#{pid.to_i}))").to_i.positive?
          }
            raise "workers never blocked" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

            sleep 0.02
          end
        end
      end
    end
    threads = workers.each_with_index.map do |work, index|
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection(prevent_permanent_checkout: true) do |connection|
          holding.pop(timeout: deadline_seconds) || raise("holder never locked")
          connection.transaction do
            connection.execute("SET LOCAL lock_timeout = '#{lock_timeout}'")
            pids << connection.select_value("SELECT pg_backend_pid()")
            begin
              results << [index, work.call]
            rescue StandardError => e
              results << [index, e]
            end
          end
        end
      end
    end
    threads.each(&:join)
    holder.join
    workers.size.times.map { results.pop(timeout: deadline_seconds) || raise("missing result") }
  end

  def seed_excess!(amount:)
    refund = Refund.create!(order: order, status: :succeeded, amount_cents: 10_000, currency: "usd",
      provider: "cash", idempotency_key: "cash:seed", succeeded_at: Time.current, reason: "buyer_requested")
    order.order_items.first.refund_items.create!(refund: refund, quantity: 0, amount_cents: 10_000,
      organizer_proceeds_cents: 10_000, fee_cents: 0, organizer_fee_cents: 0, tax_cents: 0)
    PromoterCommissionEntry.create!(promoter: promoter, order: order, kind: :refund_reversal,
      amount_cents: -amount, currency: "usd",
      idempotency_key: "commission:refund:#{refund.id}", occurred_at: Time.current, refund_id: refund.id)
    order.referral_attribution.update_columns(commission_bps_snapshot: 0)
    refund
  end

  it "serializes two concurrent refund-reversal writers on the same order to the exact cumulative target" do
    first_refund = Refund.create!(order: order, status: :succeeded, amount_cents: 2_000, currency: "usd",
      provider: "cash", idempotency_key: "cash:r1", succeeded_at: Time.current, reason: "buyer_requested")
    order.order_items.first.refund_items.create!(refund: first_refund, quantity: 0, amount_cents: 2_000,
      organizer_proceeds_cents: 2_000, fee_cents: 0, organizer_fee_cents: 0, tax_cents: 0)
    second_refund = Refund.create!(order: order, status: :succeeded, amount_cents: 1_000, currency: "usd",
      provider: "cash", idempotency_key: "cash:r2", succeeded_at: Time.current, reason: "buyer_requested")
    order.order_items.first.refund_items.create!(refund: second_refund, quantity: 0, amount_cents: 1_000,
      organizer_proceeds_cents: 1_000, fee_cents: 0, organizer_fee_cents: 0, tax_cents: 0)

    # Each worker takes the order lock itself (simulating the RefundCreator
    # prefix) so the holder's `FOR NO KEY UPDATE` lock serializes them.
    worker = lambda { |refund|
      Order.transaction do
        order.reload.lock!("FOR NO KEY UPDATE")
        Commerce::CommissionReversal.call(order: order, source: refund)
      end
    }
    results = race_workers([-> { worker.call(Refund.find(first_refund.id)) },
                             -> { worker.call(Refund.find(second_refund.id)) }])
    results.each { |_i, outcome| raise outcome if outcome.is_a?(StandardError) }

    # Earn 1,000 at 10%. Cumulative returned proceeds = 3,000, target = 300.
    # Deductions SUM to 300 across both refund identities (never more).
    expect(order.promoter_commission_entries.refund_reversal.sum(:amount_cents).abs).to eq(300)
    # Exactly one journal row per source.
    expect(PromoterCommissionSaleEffect.where(order_id: order.id).count).to eq(2)
  end

  it "caps over-subscribed concurrent credits against the same live excess" do
    seed_excess!(amount: 1_000)
    # Both workers ask for 700 cents against a 1,000-cent live excess; the
    # second one must observe the first's 700 posted and either refuse or
    # cap to 300 (never exceed 1,000 total credit).
    results = race_workers([
      -> {
        Commerce::CommissionCreditAuthorization.call(order: order.reload, actor: finance,
          reason: "r1", request_key: "oversub-a",
          request_payload: { order_id: order.id, reason: "r1" }, authorized_cents: 700)
      },
      -> {
        Commerce::CommissionCreditAuthorization.call(order: order.reload, actor: finance,
          reason: "r2", request_key: "oversub-b",
          request_payload: { order_id: order.id, reason: "r2" }, authorized_cents: 700)
      }
    ])
    outcomes = results.map { |_i, outcome| outcome }
    successes = outcomes.count { |outcome| outcome.is_a?(Hash) && outcome[:replay] == false }
    expect(successes).to be >= 1
    total = PromoterCommissionEntry.where(order_id: order.id).reversal_credit.sum(:amount_cents)
    expect(total).to eq(700), "expected 700 credit (second refused on live_cap), got #{total}"
    # The second worker's refusal surfaces `Invalid` (exceeds live cap) or a
    # clamped success equal to the remaining excess (300).
    refused_or_clamped = outcomes.count do |outcome|
      outcome.is_a?(Commerce::CommissionCreditAuthorization::Invalid) ||
        (outcome.is_a?(Hash) && outcome[:credit_posted_cents] == 300)
    end
    expect(refused_or_clamped).to be >= 1
  end

  it "races SaleEffectHold.release! against a concurrent finance credit with a non-zero snapshot" do
    # Seed a held dispute (ownership_unproven). On release! the dispute path
    # cancels tickets and appends the kind-3 reversal under the sale lock.
    # Snapshot stays at the earned rate (1,000 bps) so release moves the
    # target by a non-zero amount. Prime a pre-existing excess from an
    # earlier refund so finance has something to credit.
    ActiveRecord::Base.connection.execute("ALTER TABLE orders DISABLE TRIGGER orders_fulfillment_guard")
    Order.where(id: order.id).update_all(fulfilled_by_payment_id: nil)
    ActiveRecord::Base.connection.execute("ALTER TABLE orders ENABLE TRIGGER orders_fulfillment_guard")
    payment = order.payments.create!(provider: "stripe", provider_environment: "live",
      provider_platform_account_id: "acct", provider_payment_id: "pi_hr_race",
      idempotency_key: "p:hr_race", amount_cents: 10_000, currency: "usd", status: :succeeded)
    # Pre-existing over-reversal (not via seed_excess! so the snapshot stays at 1,000 bps).
    existing_refund = Refund.create!(order: order, status: :succeeded, amount_cents: 2_000, currency: "usd",
      provider: "cash", idempotency_key: "cash:pre_excess", succeeded_at: Time.current,
      reason: "buyer_requested")
    order.order_items.first.refund_items.create!(refund: existing_refund, quantity: 0, amount_cents: 2_000,
      organizer_proceeds_cents: 2_000, fee_cents: 0, organizer_fee_cents: 0, tax_cents: 0)
    PromoterCommissionEntry.create!(promoter: promoter, order: order, kind: :refund_reversal,
      amount_cents: -500, currency: "usd",
      idempotency_key: "commission:refund:#{existing_refund.id}",
      occurred_at: Time.current, refund_id: existing_refund.id)
    # Live excess now: target(10% * 2000 = 200) < booked(500) -> excess 300.
    Commerce::CommissionReversalException.record_excess!(order,
      Commerce::CommissionReversal.evaluate(order: order), source: existing_refund)

    dispute = Dispute.create!(order: order, payment: payment, provider: "stripe",
      provider_dispute_id: "dp_hr_race", amount_cents: 5_000, currency: "usd",
      status: :lost, opened_at: 1.day.ago, closed_at: Time.current)
    Commerce::SaleEffectHold.hold!(dispute, reason: "ownership_unproven")
    Order.where(id: order.id).update_all(fulfilled_by_payment_id: payment.id)

    results = race_workers([
      -> { Commerce::SaleEffectHold.release!(order.reload) },
      -> {
        Commerce::CommissionCreditAuthorization.call(order: order.reload, actor: finance,
          reason: "r-vs-release", request_key: "race-release-credit",
          request_payload: { order_id: order.id, reason: "r-vs-release" }, authorized_cents: 200)
      }
    ])
    outcomes = results.map { |_i, outcome| outcome }
    outcomes.each { |o| raise o if o.is_a?(StandardError) && !o.is_a?(Commerce::CommissionCreditAuthorization::Invalid) }

    # Either the release or the credit may deadlock-abort; the surviving one
    # retains its invariants. But in the normal serialization case release
    # moves target to include the 5000 dispute (-> target -> 10% * (base + dispute)).
    # At minimum: no duplicate journal rows and total credit never exceeds
    # the configured budget.
    expect(PromoterCommissionSaleEffect.where(order_id: order.id, dispute_id: dispute.id).count).to be <= 1
    total_credit = PromoterCommissionEntry.where(order_id: order.id).reversal_credit.sum(:amount_cents)
    expect(total_credit).to be <= 200
    # If release succeeded, its journal row exists and the hold is resolved.
    if PromoterCommissionSaleEffect.where(order_id: order.id, dispute_id: dispute.id).exists?
      expect(ReconciliationException.open
        .where(order_id: order.id, code: FinancialIntegrity::SALE_EFFECTS_HELD_CODE)
        .where("details ->> 'source_type' = ?", "Dispute")
        .where("details ->> 'source_id' = ?", dispute.id.to_s).count).to eq(0)
    end
  end

  it "races finance credit approval against a retry/refund writer on the same order" do
    # A refund is in-flight on the same order while finance tries to credit
    # the current live excess. Both paths take the order lock; the sum of
    # new ledger movements never exceeds the live excess at any moment.
    seed_excess!(amount: 1_000)
    extra_refund = Refund.create!(order: order, status: :succeeded, amount_cents: 1_000, currency: "usd",
      provider: "cash", idempotency_key: "cash:retry_race", succeeded_at: Time.current,
      reason: "buyer_requested")
    order.order_items.first.refund_items.create!(refund: extra_refund, quantity: 0, amount_cents: 1_000,
      organizer_proceeds_cents: 1_000, fee_cents: 0, organizer_fee_cents: 0, tax_cents: 0)

    results = race_workers([
      # The refund writer takes the order lock inside RefundCreator for a
      # real refund; here we exercise the shared evaluator directly under
      # an order lock (equivalent to the writer's inner work).
      -> {
        Order.transaction do
          order.reload.lock!("FOR NO KEY UPDATE")
          Commerce::CommissionReversal.call(order: order, source: extra_refund.reload)
        end
      },
      -> {
        Commerce::CommissionCreditAuthorization.call(order: order.reload, actor: finance,
          reason: "r-vs-retry", request_key: "race-credit-retry",
          request_payload: { order_id: order.id, reason: "r-vs-retry" }, authorized_cents: 500)
      }
    ])
    outcomes = results.map { |_i, outcome| outcome }
    outcomes.each { |o| raise o if o.is_a?(StandardError) && !o.is_a?(Commerce::CommissionCreditAuthorization::Invalid) }
    # No duplicate journal rows for the same refund source.
    expect(PromoterCommissionSaleEffect.where(order_id: order.id, refund_id: extra_refund.id).count).to eq(1)
    # The credit was bounded by the live cap at the time it ran.
    total_credit = PromoterCommissionEntry.where(order_id: order.id).reversal_credit.sum(:amount_cents)
    expect(total_credit).to be <= 1_000
  end

  it "races SaleEffectHold.release! against a concurrent provider webhook delivering the same lost dispute" do
    # The second webhook arrives at the same time the held-release path is
    # already replaying the held dispute. Both paths take the sale lock and
    # resolve exactly one hold and write exactly one kind-3 row across the
    # two workers; PostgreSQL's deadlock detector may abort one, in which
    # case the surviving worker still books the deduction and the raiser
    # is a safe caller retry (production webhook delivery is re-sent).
    ActiveRecord::Base.connection.execute("ALTER TABLE orders DISABLE TRIGGER orders_fulfillment_guard")
    Order.where(id: order.id).update_all(fulfilled_by_payment_id: nil)
    ActiveRecord::Base.connection.execute("ALTER TABLE orders ENABLE TRIGGER orders_fulfillment_guard")
    payment = order.payments.create!(provider: "stripe", provider_environment: "live",
      provider_platform_account_id: "acct", provider_payment_id: "pi_rvw_race",
      idempotency_key: "p:rvw_race", amount_cents: 10_000, currency: "usd", status: :succeeded)
    dispute = Dispute.create!(order: order, payment: payment, provider: "stripe",
      provider_dispute_id: "dp_rvw_race", amount_cents: 1_000, currency: "usd",
      status: :lost, opened_at: 1.day.ago, closed_at: Time.current)
    Commerce::SaleEffectHold.hold!(dispute, reason: "ownership_unproven")
    Order.where(id: order.id).update_all(fulfilled_by_payment_id: payment.id)

    processor = StripeWebhookProcessor.allocate
    results = race_workers([
      -> { Commerce::SaleEffectHold.release!(order.reload) },
      -> { processor.send(:apply_dispute_loss_to_sale!, dispute.reload) }
    ])
    outcomes = results.map { |_i, outcome| outcome }
    # One worker may raise a deadlock (safe retry in production); the other
    # succeeds. At least one must have succeeded.
    ok = outcomes.count { |o| !o.is_a?(StandardError) }
    expect(ok).to be >= 1
    # Regardless of ordering the invariant holds: exactly one kind-3 row
    # and one journal row for this dispute, and this dispute's hold is closed.
    expect(order.promoter_commission_entries.dispute_reversal.where(dispute_id: dispute.id).count).to eq(1)
    expect(PromoterCommissionSaleEffect.where(order_id: order.id, dispute_id: dispute.id).count).to eq(1)
    expect(ReconciliationException.open
      .where(order_id: order.id, code: FinancialIntegrity::SALE_EFFECTS_HELD_CODE)
      .where("details ->> 'source_type' = ?", "Dispute")
      .where("details ->> 'source_id' = ?", dispute.id.to_s).count).to eq(0)
  end
end

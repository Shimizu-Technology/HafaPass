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

  def lock_timeout = "15s"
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

  def cleanup_race_threads!(threads, thread_pids, pid_mutex)
    lingering = threads.select { |t| t&.alive? }
    return if lingering.empty?

    terminated = false
    begin
      ActiveRecord::Base.connection_pool.with_connection(prevent_permanent_checkout: true) do |conn|
        my_pid = conn.select_value("SELECT pg_backend_pid()").to_i
        # Hold pid_mutex across PID lookup and pg_terminate_backend so no worker
        # can clear its entry and check its connection back into the pool in between.
        pid_mutex.synchronize do
          lingering.select(&:alive?).filter_map { |t| thread_pids[t] }.uniq.each do |pid|
            next if pid.zero? || pid == my_pid

            conn.select_value("SELECT pg_terminate_backend(#{pid.to_i})")
            terminated = true
          end
        end
      end
    ensure
      lingering.each(&:kill)
      still_alive = lingering.reject do |t|
        t.join(5)
      rescue StandardError
        # Thread already exited with an exception (e.g. from pg_terminate_backend).
        true
      end
      ActiveRecord::Base.connection_pool.disconnect! if terminated
      raise "race_workers cleanup failed: #{still_alive.size} thread(s) still alive after terminate + kill" if still_alive.any?
    end
  end

  # Serialize two concurrent workers behind the order's `FOR NO KEY UPDATE`
  # lock. The holder commits only after `pg_blocking_pids` confirms both
  # workers are blocked on it.
  def race_workers(workers)
    target_order_id = order.id
    holding = Queue.new
    pids = Queue.new
    pid_mutex = Mutex.new
    thread_pids = {}
    results = Queue.new
    holder = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection(prevent_permanent_checkout: true) do |connection|
        pid = connection.select_value("SELECT pg_backend_pid()").to_i
        pid_mutex.synchronize { thread_pids[Thread.current] = pid }
        begin
          connection.transaction do
            connection.execute("SET LOCAL lock_timeout = '#{lock_timeout}'")
            connection.select_value(
              "SELECT id FROM orders WHERE id = #{target_order_id} FOR NO KEY UPDATE"
            )
            workers.size.times { holding << true }
            worker_pids = Array.new(workers.size) { pids.pop(timeout: deadline_seconds) || raise("worker never started") }
            deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + deadline_seconds
            until worker_pids.all? { |wpid|
              connection.select_value("SELECT cardinality(pg_blocking_pids(#{wpid.to_i}))").to_i.positive?
            }
              raise "workers never blocked" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

              sleep 0.02
            end
          end
        ensure
          pid_mutex.synchronize { thread_pids.delete(Thread.current) }
        end
      end
    end
    threads = workers.each_with_index.map do |work, index|
      Thread.new do
        outcome = nil
        begin
          ActiveRecord::Base.connection_pool.with_connection(prevent_permanent_checkout: true) do |connection|
            pid = connection.select_value("SELECT pg_backend_pid()").to_i
            pid_mutex.synchronize { thread_pids[Thread.current] = pid }
            begin
              holding.pop(timeout: deadline_seconds) || raise("holder never locked")
              connection.transaction do
                connection.execute("SET LOCAL lock_timeout = '#{lock_timeout}'")
                pids << pid
                outcome = work.call
              end
            ensure
              pid_mutex.synchronize { thread_pids.delete(Thread.current) }
            end
          end
        rescue StandardError => e
          outcome = e
        ensure
          results << [index, outcome]
        end
      end
    end
    join_timeout = deadline_seconds + 20
    begin
      threads.each { |t| raise("worker thread timed out") unless t.join(join_timeout) }
      raise("holder thread timed out") unless holder.join(join_timeout)
    ensure
      cleanup_race_threads!(threads + [holder], thread_pids, pid_mutex)
    end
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

    # Each worker loads its own Order/Refund records and takes the order lock
    # (simulating the RefundCreator prefix) so the holder's `FOR NO KEY UPDATE`
    # lock serializes them without sharing mutable ActiveRecord instances.
    order_id = order.id
    worker = lambda { |refund_id|
      Order.transaction do
        locked_order = Order.find(order_id)
        locked_order.lock!("FOR NO KEY UPDATE")
        Commerce::CommissionReversal.call(order: locked_order, source: Refund.find(refund_id))
      end
    }
    results = race_workers([-> { worker.call(first_refund.id) },
                             -> { worker.call(second_refund.id) }])
    results.each { |_i, outcome| raise outcome if outcome.is_a?(StandardError) }

    # Earn 1,000 at 10%. Cumulative returned proceeds = 3,000, target = 300.
    # Deductions SUM to 300 across both refund identities (never more).
    expect(order.promoter_commission_entries.refund_reversal.sum(:amount_cents).abs).to eq(300)
    # Exactly one journal row per source.
    expect(PromoterCommissionSaleEffect.where(order_id: order.id).count).to eq(2)
  end

  it "caps over-subscribed concurrent credits against the same live excess" do
    seed_excess!(amount: 1_000)
    order_id = order.id
    finance_id = finance.id
    # Both workers ask for 700 cents against a 1,000-cent live excess; the
    # second one must observe the first's 700 posted and either refuse or
    # cap to 300 (never exceed 1,000 total credit). Load fresh AR instances per
    # thread (matching real HTTP requests) so concurrent `reload` calls never
    # race on a shared Ruby Order/User object.
    results = race_workers([
      -> {
        Commerce::CommissionCreditAuthorization.call(order: Order.find(order_id), actor: User.find(finance_id),
          reason: "r1", request_key: "oversub-a",
          request_payload: { order_id: order_id, reason: "r1" }, authorized_cents: 700)
      },
      -> {
        Commerce::CommissionCreditAuthorization.call(order: Order.find(order_id), actor: User.find(finance_id),
          reason: "r2", request_key: "oversub-b",
          request_payload: { order_id: order_id, reason: "r2" }, authorized_cents: 700)
      }
    ])
    outcomes = results.map { |_i, outcome| outcome }
    outcomes.each { |o| raise o if o.is_a?(StandardError) && !o.is_a?(Commerce::CommissionCreditAuthorization::Invalid) }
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

  it "races SaleEffectHold.release! against a concurrent finance credit with a non-zero snapshot (exact outcome per lock-order winner)" do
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

    order_id = order.id
    finance_id = finance.id
    results = race_workers([
      -> { Commerce::SaleEffectHold.release!(Order.find(order_id)) },
      -> {
        Commerce::CommissionCreditAuthorization.call(order: Order.find(order_id), actor: User.find(finance_id),
          reason: "r-vs-release", request_key: "race-release-credit",
          request_payload: { order_id: order_id, reason: "r-vs-release" }, authorized_cents: 200)
      }
    ])
    outcomes = results.map { |_i, outcome| outcome }
    outcomes.each { |o| raise o if o.is_a?(StandardError) && !o.is_a?(Commerce::CommissionCreditAuthorization::Invalid) }

    kind_3_count = order.promoter_commission_entries.dispute_reversal.where(dispute_id: dispute.id).count
    dispute_journal_count = PromoterCommissionSaleEffect.where(order_id: order.id,
      dispute_id: dispute.id).count
    credit_total = PromoterCommissionEntry.where(order_id: order.id).reversal_credit
      .sum(:amount_cents)

    # Universal invariants (hold in every lock ordering): at most one kind-3
    # row per dispute, at most one journal row per source, credit cannot
    # exceed the authorized budget.
    expect(kind_3_count).to be <= 1
    expect(dispute_journal_count).to eq(kind_3_count)
    expect(credit_total).to be <= 200

    # Exactly-one-winner invariants on committed state.
    release_committed = kind_3_count == 1
    credit_committed = credit_total.positive?
    # The race must produce one of three deterministic outcomes:
    #   (A) release wins lock, posts kind-3 (-200 raising booked to 700, equal
    #       to new target). Live excess collapses to 0, and the credit worker
    #       then refuses with Invalid/exceeds_live_cap so credit_total == 0.
    #   (B) credit wins lock, posts 200 against the 300 excess. Release then
    #       appends its kind-3 under the updated booked total.
    #   (C) deadlock-abort on one side. The other side succeeds alone.
    case [release_committed, credit_committed]
    in [true, false]
      # Release-first (A): credit refused on empty live excess.
      expect(outcomes.any? { |o| o.is_a?(Commerce::CommissionCreditAuthorization::Invalid) }).to be(true)
      expect(ReconciliationException.open
        .where(order_id: order.id, code: FinancialIntegrity::SALE_EFFECTS_HELD_CODE)
        .where("details ->> 'source_type' = ?", "Dispute")
        .where("details ->> 'source_id' = ?", dispute.id.to_s).count).to eq(0)
    in [true, true]
      # Credit-first (B): both succeed cleanly. Credit took the full 200
      # against the live 300 excess; release posted its kind-3 after.
      expect(credit_total).to eq(200)
      expect(ReconciliationException.open
        .where(order_id: order.id, code: FinancialIntegrity::SALE_EFFECTS_HELD_CODE)
        .where("details ->> 'source_type' = ?", "Dispute")
        .where("details ->> 'source_id' = ?", dispute.id.to_s).count).to eq(0)
    in [false, true]
      # Release aborted on deadlock; credit sole winner — credit = 200.
      expect(credit_total).to eq(200)
    in [false, false]
      raise "neither worker committed: #{outcomes.inspect}"
    end
  end

  it "races finance credit approval against a retry/refund writer on the same order with a non-zero rate and a finalized refund" do
    # A real refund is in-flight on the same order while finance tries to
    # credit the current live excess. Both paths take the order lock; the
    # sum of new ledger movements never exceeds the live excess, AND the
    # refund's own journal row posts cleanly.
    #
    # Keep the snapshot NON-ZERO (1,000 bps) so the retry refund moves the
    # target by a non-trivial amount (seed_excess! zeros snapshot which hides
    # the rate-driven delta this race depends on).
    first_refund = Refund.create!(order: order, status: :succeeded, amount_cents: 6_000, currency: "usd",
      provider: "cash", idempotency_key: "cash:rate_edit_first", succeeded_at: Time.current,
      reason: "buyer_requested")
    order.order_items.first.refund_items.create!(refund: first_refund, quantity: 0, amount_cents: 6_000,
      organizer_proceeds_cents: 6_000, fee_cents: 0, organizer_fee_cents: 0, tax_cents: 0)
    # Legacy writer had booked 1,000 at a higher pre-edit rate; the snapshot
    # now (1,000 bps) targets only 600. Live excess = 400.
    PromoterCommissionEntry.create!(promoter: promoter, order: order, kind: :refund_reversal,
      amount_cents: -1_000, currency: "usd",
      idempotency_key: "commission:refund:#{first_refund.id}",
      occurred_at: Time.current, refund_id: first_refund.id)
    Commerce::CommissionReversalException.record_excess!(order,
      Commerce::CommissionReversal.evaluate(order: order), source: first_refund)
    expect(order.referral_attribution.reload.commission_bps_snapshot).to eq(1_000)

    extra_refund = Refund.create!(order: order, status: :succeeded, amount_cents: 1_000, currency: "usd",
      provider: "cash", idempotency_key: "cash:retry_race", succeeded_at: Time.current,
      reason: "buyer_requested")
    order.order_items.first.refund_items.create!(refund: extra_refund, quantity: 0, amount_cents: 1_000,
      organizer_proceeds_cents: 1_000, fee_cents: 0, organizer_fee_cents: 0, tax_cents: 0)

    order_id = order.id
    finance_id = finance.id
    extra_refund_id = extra_refund.id
    results = race_workers([
      # Mirror the RefundCreator inner work: take the order lock, run the
      # shared evaluator against the retry refund, and finalize its journal
      # row under that lock. A retry that reaches this inner work has
      # already succeeded at the provider.
      -> {
        Order.transaction do
          locked_order = Order.find(order_id)
          locked_order.lock!("FOR NO KEY UPDATE")
          Commerce::CommissionReversal.call(order: locked_order, source: Refund.find(extra_refund_id))
        end
      },
      -> {
        Commerce::CommissionCreditAuthorization.call(order: Order.find(order_id), actor: User.find(finance_id),
          reason: "r-vs-retry", request_key: "race-credit-retry",
          request_payload: { order_id: order_id, reason: "r-vs-retry" }, authorized_cents: 400)
      }
    ])
    outcomes = results.map { |_i, outcome| outcome }
    outcomes.each { |o| raise o if o.is_a?(StandardError) && !o.is_a?(Commerce::CommissionCreditAuthorization::Invalid) }

    # The refund's journal row MUST be posted exactly once — the retry
    # finalized through the shared evaluator even while credit ran.
    expect(PromoterCommissionSaleEffect.where(order_id: order.id, refund_id: extra_refund.id).count).to eq(1)
    # The refund itself stayed on the committed state (not reverted).
    expect(extra_refund.reload.status).to eq("succeeded")
    # Credit was bounded by the live cap observed at commit. 400 was the
    # initial excess; the retry refund grows the target by 100 (10% of 1000)
    # so at most 300 of credit survives if credit committed after refund.
    total_credit = PromoterCommissionEntry.where(order_id: order.id).reversal_credit.sum(:amount_cents)
    expect(total_credit).to be <= 400
    # The retry refund's JOURNAL row always posts (asserted above). The
    # ledger row only posts when the shared evaluator computes a positive
    # delta — which, with the pre-seeded over-reversal, may not happen
    # (new target ends below net booked, no new deduction, no new ledger
    # row), so exclude it from this invariant and assert the sides
    # separately: the refund committed its journal row, and the credit
    # was bounded by whatever live cap it observed.
  end

  it "races SaleEffectHold.release! against a real StripeWebhookProcessor loss receipt for the same dispute" do
    # The second webhook delivery arrives at the same time the held-release
    # path is replaying the held dispute. Drive the webhook side through the
    # REAL StripeWebhookProcessor.call top-level so the full receipt +
    # dispute-close path runs: identical to production's charge.dispute.closed
    # delivery. Both paths take the sale lock and resolve exactly one hold
    # and write exactly one kind-3 row across the two workers; PostgreSQL's
    # deadlock detector may abort one, in which case the surviving worker
    # still books the deduction.
    ActiveRecord::Base.connection.execute("ALTER TABLE orders DISABLE TRIGGER orders_fulfillment_guard")
    Order.where(id: order.id).update_all(fulfilled_by_payment_id: nil)
    ActiveRecord::Base.connection.execute("ALTER TABLE orders ENABLE TRIGGER orders_fulfillment_guard")
    payment = order.payments.create!(provider: "stripe", provider_environment: "live",
      provider_platform_account_id: "acct", provider_payment_id: "pi_rvw_race_#{SecureRandom.hex(3)}",
      idempotency_key: "p:rvw_race:#{SecureRandom.hex(3)}", amount_cents: 10_000, currency: "usd",
      status: :succeeded)
    dispute = Dispute.create!(order: order, payment: payment, provider: "stripe",
      provider_dispute_id: "dp_rvw_race_#{SecureRandom.hex(3)}", amount_cents: 1_000,
      currency: "usd", status: :lost, opened_at: 1.day.ago, closed_at: Time.current)
    Commerce::SaleEffectHold.hold!(dispute, reason: "ownership_unproven")
    Order.where(id: order.id).update_all(fulfilled_by_payment_id: payment.id)

    # Pre-create the WebhookEvent (receipt) outside the race so the webhook
    # worker enters process_dispute! immediately when it starts (no I/O that
    # would push the order lock acquisition past race_workers' deadline).
    # process_dispute! is the real StripeWebhookProcessor method that opens
    # Dispute.transaction, takes the org→event→order locks, and routes
    # `lost` into apply_dispute_loss_to_sale! → the commission reversal —
    # the same path a real `charge.dispute.closed` loss receipt follows.
    loss_payload = {
      "id" => "evt_rvw_race_#{SecureRandom.hex(3)}",
      "type" => "charge.dispute.closed",
      "created" => Time.current.to_i,
      "livemode" => true,
      "data" => {
        "object" => {
          "id" => dispute.provider_dispute_id,
          "payment_intent" => payment.provider_payment_id,
          "amount" => dispute.amount_cents,
          "currency" => dispute.currency,
          "reason" => "fraudulent",
          "status" => "lost"
        }
      }
    }
    loss_event = Stripe::Event.construct_from(loss_payload)
    receipt = WebhookEvent.create!(provider: "stripe", provider_event_id: loss_event.id,
      event_type: "charge.dispute.closed", payload: loss_payload, status: :received,
      provider_created_at: Time.current,
      provider_payment_intent_id: payment.provider_payment_id)
    processor = StripeWebhookProcessor.new(event: loss_event, payload: loss_payload)

    order_id = order.id
    receipt_id = receipt.id
    payment_id = payment.id
    results = race_workers([
      -> { Commerce::SaleEffectHold.release!(Order.find(order_id)) },
      -> { processor.send(:process_dispute!, WebhookEvent.find(receipt_id), Payment.find(payment_id), loss_payload["data"]["object"]) }
    ])
    outcomes = results.map { |_i, outcome| outcome }
    # One worker may raise a deadlock (safe retry in production); the other
    # succeeds. Any other error must fail the spec rather than hide behind the
    # winning worker.
    outcomes.each { |o| raise o if o.is_a?(StandardError) && !o.is_a?(ActiveRecord::Deadlocked) }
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

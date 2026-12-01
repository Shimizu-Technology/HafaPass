# frozen_string_literal: true

require "rails_helper"
require "timeout"

# Paid checkout at sales open (docs/qa/hosted-rush-2026-11-30, findings 3 and
# 6): payment resume takes the event lock only when the provider says the
# payment succeeded or was cancelled, and the expiry job runs its Stripe calls
# in parallel outside every lock. Real connections and threads.
#
# EVENT_LOCK_PROFILE=1 also prints, per step, the event-locked transactions,
# statements and time, plus simulated throughput with a database round trip
# (EVENT_LOCK_PROFILE_RTT_MS, default 1.05) and Stripe latency
# (EVENT_LOCK_PROFILE_STRIPE_MS, default 280). Set DB_POOL=16 for it.
RSpec.describe "Commerce event lock contention", :non_transactional do
  self.use_transactional_tests = false

  EVENT_LOCK_SQL = /FROM "events".*FOR (NO KEY )?UPDATE/
  END_SQL = /\A\s*(COMMIT|ROLLBACK)\s*\z/i

  let(:intent_statuses) { {} }
  let(:cancelled_ids) { Queue.new }

  def stripe_latency = @stripe_latency || 0

  def provider_called = @on_provider_call&.call

  before do
    raise "Concurrency specs must only run in test" unless Rails.env.test?

    clean_test_data
    SiteSetting.instance.update!(payment_mode: "test")
    allow(StripeService).to receive_messages(payment_enabled?: true, publishable_key: "pk_test_contention")
    allow(StripeService).to receive(:create_payment_intent) do |order, idempotency_key:, **|
      sleep stripe_latency
      OpenStruct.new(id: "pi_contention_#{order.id}", client_secret: "#{idempotency_key}_secret",
        allowed_payment_method_types: ["card"], payment_method_types: ["card"])
    end
    allow(StripeService).to receive(:retrieve_payment_intent) do |payment|
      provider_called
      sleep stripe_latency
      status = intent_statuses.fetch(payment.provider_payment_id, "requires_payment_method")
      @after_retrieve&.call(payment)
      OpenStruct.new(id: payment.provider_payment_id, amount: payment.amount_cents, currency: payment.currency,
        livemode: payment.provider_environment == "live", status: status,
        amount_received: status == "succeeded" ? payment.amount_cents : 0,
        client_secret: "#{payment.provider_payment_id}_secret",
        allowed_payment_method_types: ["card"], payment_method_types: ["card"])
    end
    allow(StripeService).to receive(:cancel_payment_intent) do |intent_id, **|
      provider_called
      @before_cancel&.call(intent_id)
      sleep stripe_latency
      # Stripe refuses to cancel an intent that has succeeded.
      if intent_statuses[intent_id] == "succeeded"
        raise Stripe::InvalidRequestError.new("This PaymentIntent's status is succeeded", nil)
      end

      cancelled_ids << intent_id
      OpenStruct.new(id: intent_id, status: "canceled")
    end
    allow(EmailService).to receive(:send_order_confirmation_async)
    allow(LateCaptureRefundJob).to receive(:perform_later)
  end

  after { clean_test_data }

  let(:event) { create(:event, :published, starts_at: 5.days.from_now) }
  let(:ticket_type) { create(:ticket_type, event: event, price_cents: 2500, quantity_available: 50, max_per_order: 10) }

  def paid_checkout(index, quantity: 1, type: ticket_type)
    Commerce::OrderCreator.call(event: Event.find(type.event_id),
      line_items: [{ ticket_type_id: type.id, quantity: quantity }],
      buyer_email: "contention-#{index}@example.invalid", buyer_name: "Contention Buyer #{index}").order
  end

  def lapse!(order)
    order.update_columns(expires_at: 1.minute.ago)
    order.inventory_holds.update_all(expires_at: 1.minute.ago)
    order
  end

  def payment_id(order)
    order.payments.order(:id).last.provider_payment_id
  end

  # Holds the event row FOR NO KEY UPDATE, as a checkout does, until released.
  def holding_event_lock(event)
    locked = Queue.new
    release = Queue.new
    holder = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        Event.transaction do
          Event.lock("FOR NO KEY UPDATE").find(event.id)
          locked << true
          Timeout.timeout(15) { release.pop }
        end
      end
    end
    Timeout.timeout(5) { locked.pop }
    yield
  ensure
    release&.push(true)
    holder&.join(10)
  end

  def with_lock_timeout(value)
    connection = ActiveRecord::Base.connection
    connection.execute("SET lock_timeout = '#{value}'")
    yield
  ensure
    connection&.execute("SET lock_timeout = 0")
  end

  describe "payment resume" do
    it "returns the unpaid intent while a checkout holds the event lock" do
      order = paid_checkout(1)

      recovery = holding_event_lock(event) do
        with_lock_timeout("1s") { Commerce::PaymentRecovery.call(order: Order.find(order.id)) }
      end

      expect(recovery.payment_intent.id).to eq(payment_id(order))
      expect(recovery.payment_state).to eq("requires_payment_method")
      expect(order.reload).to be_pending
      expect(order.payments.last.provider_payload).to include("status" => "requires_payment_method")
    end

    it "still completes a succeeded payment under the event lock, once" do
      order = paid_checkout(1, quantity: 2)
      intent_statuses[payment_id(order)] = "succeeded"

      holding_event_lock(event) do
        expect do
          with_lock_timeout("500ms") { Commerce::PaymentRecovery.call(order: Order.find(order.id)) }
        end.to raise_error(ActiveRecord::LockWaitTimeout)
      end
      expect(order.reload).to be_pending

      2.times { Commerce::PaymentRecovery.call(order: Order.find(order.id)) }

      expect(order.reload).to be_completed
      expect(order.tickets.count).to eq(2)
      expect(ticket_type.reload.quantity_sold).to eq(2)
      expect(order.payments.last).to be_succeeded
    end

    it "still fails a cancelled payment under the event lock and releases its hold" do
      order = paid_checkout(1)
      intent_statuses[payment_id(order)] = "canceled"

      holding_event_lock(event) do
        expect do
          with_lock_timeout("500ms") { Commerce::PaymentRecovery.call(order: Order.find(order.id)) }
        end.to raise_error(ActiveRecord::LockWaitTimeout)
      end
      Commerce::PaymentRecovery.call(order: Order.find(order.id))

      expect(order.reload).to be_cancelled
      expect(order.inventory_holds.pluck(:status).uniq).to eq(["released"])
    end

    it "holds no event lock while inside its order lock, so a cancel queues on the order and nothing deadlocks" do
      order = paid_checkout(1)
      inside = Queue.new
      proceed = Queue.new
      allow(StripeService).to receive(:publishable_key) do
        inside << true
        Timeout.timeout(10) { proceed.pop }
        "pk_test_contention"
      end
      pids = Queue.new
      results = Queue.new
      recovery = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          results << [:recovery, Commerce::PaymentRecovery.call(order: Order.find(order.id))]
        end
      rescue StandardError => e
        results << [:recovery, e]
      end
      Timeout.timeout(5) { inside.pop }

      # The event row is free while recovery holds the order.
      free = Event.transaction { Event.lock("FOR NO KEY UPDATE NOWAIT").find(event.id) && true }
      expect(free).to be(true)

      canceller = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do |connection|
          pids << connection.select_value("SELECT pg_backend_pid()")
          connection.execute("SET lock_timeout = '8s'")
          Commerce::OrderLifecycle.cancel!(Order.find(order.id))
          results << [:cancel, :cancelled]
        ensure
          connection.execute("SET lock_timeout = 0")
        end
      rescue StandardError => e
        results << [:cancel, e]
      end
      pid = Timeout.timeout(5) { pids.pop }
      Timeout.timeout(5) do
        sleep 0.02 until ActiveRecord::Base.connection.select_value("SELECT cardinality(pg_blocking_pids(#{pid.to_i}))").to_i.positive?
      end
      proceed << true
      [recovery, canceller].each { |thread| thread.join(15) }
      outcomes = Array.new(2) { results.pop(timeout: 1) }.to_h

      expect(outcomes[:recovery]).to be_a(Commerce::PaymentRecovery::Result)
      expect(outcomes[:recovery].payment_intent.id).to eq(payment_id(order))
      expect(outcomes[:cancel]).to eq(:cancelled)
      expect(order.reload).to be_cancelled
      expect(order.inventory_holds.pluck(:status).uniq).to eq(["released"])
      expect(Array.new(cancelled_ids.size) { cancelled_ids.pop }).to eq([payment_id(order)])
    ensure
      proceed&.push(true)
      [recovery, canceller].compact.each { |thread| thread.kill if thread.alive? }
    end

    it "refuses lifecycle code inside an order-only lock before touching the event" do
      order = paid_checkout(1)
      statements = []
      callback = ->(*, payload) { statements << payload[:sql] }

      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
        expect do
          Commerce::OrderLifecycle.with_order_only_lock!(order) { Commerce::OrderLifecycle.fail!(order) }
        end.to raise_error(Commerce::OrderLifecycle::LockOrderViolation)
      end

      expect(statements.grep(EVENT_LOCK_SQL)).to be_empty
      expect(order.reload).to be_pending
      # The guard resets: lifecycle code works again once the block has ended.
      Commerce::OrderLifecycle.fail!(order)
      expect(order.reload).to be_cancelled
    end

    # Codex review of 6b435ec5, P1: a fee change that came due was activated
    # by the in-lock policy read (SiteSetting.instance) while resume held the
    # order. Its organization audit (KEY SHARE on the organization) then
    # waited for a waitlist order's cancel, which held the organization and
    # event while it waited for the order: PostgreSQL aborted one of them.
    it "does not activate a fee change inside its order lock, so a waitlist cancel and resume never deadlock" do
      order = waitlist_order(paid_checkout(1))
      live_payment!(order)
      change = schedule_fee_change!
      inside = Queue.new
      proceed = Queue.new
      latch_recovery_inside_order_only_lock(inside, proceed)
      pids = Queue.new
      results = Queue.new
      recovery = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do |connection|
          Thread.current[:latch_recovery] = true
          connection.execute("SET lock_timeout = '8s'")
          results << [:recovery, Commerce::PaymentRecovery.call(order: Order.find(order.id))]
        ensure
          connection.execute("SET lock_timeout = 0")
        end
      rescue StandardError => e
        results << [:recovery, e]
      end
      Timeout.timeout(5) { inside.pop }
      # The change comes due while resume holds the order.
      make_fee_change_due!(change)
      canceller = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do |connection|
          pids << connection.select_value("SELECT pg_backend_pid()")
          connection.execute("SET lock_timeout = '8s'")
          Commerce::OrderLifecycle.cancel!(Order.find(order.id))
          results << [:cancel, :cancelled]
        ensure
          connection.execute("SET lock_timeout = 0")
        end
      rescue StandardError => e
        results << [:cancel, e]
      end
      wait_until_blocked(Timeout.timeout(5) { pids.pop })
      # The cancel holds the organization and the event and waits for the order.
      expect { Organization.transaction { Organization.lock("FOR UPDATE NOWAIT").find(event.organization_id) } }
        .to raise_error(ActiveRecord::LockWaitTimeout)
      proceed << true
      [recovery, canceller].each { |thread| thread.join(20) }
      outcomes = Array.new(2) { results.pop(timeout: 1) }.to_h

      expect(outcomes.values.grep(ActiveRecord::Deadlocked)).to be_empty
      expect(outcomes[:recovery]).to be_a(Commerce::PaymentRecovery::Result)
      expect(outcomes[:recovery].payment_intent.id).to eq(payment_id(order))
      expect(outcomes[:cancel]).to eq(:cancelled)
      expect(order.reload).to be_cancelled
      expect(order.waitlist_offer.reload).to be_expired
      # Activated later, by the next reader holding no order lock.
      expect(change.reload.activated_at).to be_nil
      SiteSetting.instance
      expect(change.reload.activated_at).to be_present
      expect(AuditLog.where(action: "organization.fee_terms_activated", organization_id: event.organization_id)).to exist
    ensure
      proceed&.push(true)
      [recovery, canceller].compact.each { |thread| thread.kill if thread.alive? }
    end

    it "only reads, locks the order and payment, and writes payment bookkeeping inside its order-only locks" do
      resumable = paid_checkout(1)
      live = live_payment!(paid_checkout(2))
      mismatched = paid_checkout(3)
      allow(StripeService).to receive(:card_only_intent?).and_wrap_original do |original, intent|
        intent.id == payment_id(mismatched) ? false : original.call(intent)
      end

      admin = create(:user, :admin, email: "fee-admin@example.invalid")
      PlatformCapabilityReviews::Manager.quick_approve!(capability: "policy_register", actor: admin)
      injected = nil
      statements = order_only_lock_statements do
        # The production-only policy check (PolicyRegistry.production_approved?
        # -> PlatformCapabilities -> SiteSetting.instance) runs inside the lock.
        # Its answer does not matter here, only what it executes.
        allow(Rails.env).to receive(:production?).and_return(true)
        begin
          Commerce::PaymentRecovery.call(order: Order.find(resumable.id))
        rescue Commerce::PaymentRecovery::RecoveryError => e
          expect(e.message).to match(/Payment confirmation is unavailable/)
        end
        allow(Rails.env).to receive(:production?).and_call_original
        expect(Commerce::PaymentRecovery.call(order: Order.find(resumable.id)).payment_intent.id).to eq(payment_id(resumable))
        # A fee change comes due (on another connection) after the pre-lock
        # activation, while resume holds the order.
        allow(SiteSetting).to receive(:instance).and_wrap_original do |original|
          if Commerce::OrderLifecycle.order_only_lock_held? && injected.nil?
            injected = Thread.new do
              ActiveRecord::Base.connection_pool.with_connection { schedule_fee_change!.tap { |change| make_fee_change_due!(change) } }
            end.value
          end
          original.call
        end
        Commerce::PaymentRecovery.call(order: Order.find(live.id))
        expect { Commerce::PaymentRecovery.call(order: Order.find(mismatched.id)) }
          .to raise_error(Commerce::PaymentRecovery::RecoveryError, /needs support review/)
      end

      expect(statements).not_to be_empty
      expect(statements.reject { |sql| order_only_statement_allowed?(sql) }).to eq([])
      expect(statements.grep(/INSERT INTO "reconciliation_exceptions"/)).not_to be_empty
      expect(statements.grep(/UPDATE "payments"/)).not_to be_empty
      # The change that came due inside the lock was activated by the next
      # caller outside it (the following resume's pre-lock read).
      expect(injected).to be_present
      expect(injected.reload.activated_at).to be_present
    end

    it "refuses fee change activation inside an order-only lock, and SiteSetting.instance only reads there" do
      order = paid_checkout(1)
      change = schedule_fee_change!
      make_fee_change_due!(change)
      settings = SiteSetting.first!

      Commerce::OrderLifecycle.with_order_only_lock!(order) do
        expect { FeeChange.activate_due!(settings) }.to raise_error(Commerce::OrderLifecycle::LockOrderViolation)
        expect(SiteSetting.instance).to eq(settings)
      end

      expect(change.reload.activated_at).to be_nil
      SiteSetting.instance
      expect(change.reload.activated_at).to be_present
    end
  end

  describe "the expiry job" do
    it "expires each order and cancels each payment once when two runs overlap" do
      orders = 6.times.map { |index| lapse!(paid_checkout(index)) }
      # Both runs start at the same point (no rotation) so they meet on the
      # same orders; the rotation has its own spec.
      allow(Random).to receive(:rand).and_return(0)
      # Latch: hold each lookup until the other run has looked up the same
      # order, so both runs decide on the same orders at once. Serial runs
      # never meet here (the second finds the orders already expired).
      lookups = Hash.new(0)
      met = Queue.new
      mutex = Mutex.new
      @after_retrieve = lambda do |payment|
        count = mutex.synchronize { lookups[payment.id] += 1 }
        met << payment.id if count == 2
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 3
        sleep 0.005 until mutex.synchronize { lookups[payment.id] } >= 2 || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      end

      run_concurrently(2) { ExpireInventoryHoldsJob.perform_now(Time.current, concurrency: 3) }

      expect(met.size).to be >= 3
      expect(orders.map { |order| order.reload.status }).to all(eq("expired"))
      expect(Array.new(cancelled_ids.size) { cancelled_ids.pop }).to match_array(orders.map { |order| payment_id(order) })
      expect(AuditLog.where(action: "order.expired").group(:auditable_id).count.values).to all(eq(1))
      expect(InventoryHold.current.where(event: event).sum(:quantity)).to eq(0)
    end

    it "fulfils a delayed-webhook success exactly once when the job and the webhook race" do
      orders = 3.times.map { |index| lapse!(paid_checkout(index, quantity: 2)) }
      orders.each { |order| intent_statuses[payment_id(order)] = "succeeded" }

      outcomes = run_concurrently(2) do |index|
        if index.zero?
          ExpireInventoryHoldsJob.perform_now(Time.current, concurrency: 3)
        else
          orders.each do |order|
            payment = order.payments.order(:id).last
            Commerce::OrderLifecycle.complete!(Order.find(order.id), payment: Payment.find(payment.id),
              provider_amount_cents: payment.amount_cents, provider_currency: "usd", late_completion: true,
              provider_lookup: { provider_object_id: payment.provider_payment_id, livemode: false })
          end
        end
      end

      expect(outcomes.grep(StandardError)).to be_empty
      orders.each do |order|
        expect(order.reload).to be_completed
        expect(order.tickets.count).to eq(2)
        expect(order.payments.last).to be_succeeded
        expect(order.reconciliation_exceptions).not_to exist
      end
      expect(ticket_type.reload.quantity_sold).to eq(6)
      expect(cancelled_ids).to be_empty
    end

    # Codex review of 6b435ec5, minor 4: force the success into the window
    # between the job's lookup (unpaid) and its cancel.
    it "never cancels an intent that succeeds after the lookup and before the cancel; the follow-up refunds it" do
      order = lapse!(paid_checkout(1, quantity: 2))
      intent_id = payment_id(order)
      about_to_cancel = Queue.new
      webhook_done = Queue.new
      @before_cancel = lambda do |id|
        next unless id == intent_id

        about_to_cancel << true
        Timeout.timeout(10) { webhook_done.pop }
      end
      webhook = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          Timeout.timeout(10) { about_to_cancel.pop }
          intent_statuses[intent_id] = "succeeded"
          late_webhook!(order)
        ensure
          webhook_done << true
        end
      end

      ExpireInventoryHoldsJob.perform_now(Time.current, concurrency: 1)
      webhook.join(10)

      payment = order.payments.order(:id).last
      expect(order.reload).to be_expired
      expect(payment.reload).to be_succeeded
      expect(cancelled_ids).to be_empty
      expect(order.reconciliation_exceptions.pluck(:code))
        .to contain_exactly("late_payment_success_after_inventory_release", "provider_payment_cancel_failed")
      expect(LateCaptureRefundJob).to have_received(:perform_later).with(payment.id).once
      expect(payment.provider_cancel_due_at).to be_present

      # The follow-up rechecks, finds the success and stops; it never cancels.
      ProviderCancelFollowUpJob.perform_now(payment.provider_cancel_due_at + 1.second)

      expect(payment.reload.provider_cancel_due_at).to be_nil
      expect(cancelled_ids).to be_empty
      expect(order.reconciliation_exceptions.where(code: "late_payment_success_after_inventory_release").count).to eq(1)
      expect(LateCaptureRefundJob).to have_received(:perform_later).with(payment.id).once
      expect(order.tickets).to be_empty
    ensure
      webhook&.kill if webhook&.alive?
    end

    it "records a cancel failure order-first, so it waits behind an order -> payment lifecycle path instead of deadlocking" do
      order = paid_checkout(1)
      payment = order.payments.order(:id).last
      payment.update_columns(provider_cancel_due_at: 5.minutes.ago, provider_cancel_attempts: 0)
      holding = Queue.new
      release = Queue.new
      failing_pid = Queue.new
      # The lifecycle path holds the order, then (after failed! has started)
      # takes the payment. failed! locking the payment first would deadlock.
      lifecycle = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          Commerce::OrderLifecycle.with_order_lock!(Order.find(order.id)) do
            holding << backend_pid
            Timeout.timeout(10) { release.pop }
            Payment.find(payment.id).lock!
          end
        end
      end
      lifecycle_pid = Timeout.timeout(10) { holding.pop }

      failing = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          failing_pid << backend_pid
          Commerce::ProviderCancelFollowUp.failed!(Payment.find(payment.id), Stripe::RateLimitError.new("slow"), attempt: 0)
        end
      end
      # failed! is waiting in PostgreSQL on the lifecycle's order lock, holding no payment lock.
      wait_until_blocked_by(Timeout.timeout(5) { failing_pid.pop }, lifecycle_pid)
      release << true
      Timeout.timeout(10) { [lifecycle.value, failing.value] }

      expect(ReconciliationException.where(payment_id: payment.id, code: "provider_payment_cancel_failed").count).to eq(1)
    ensure
      release&.push(true)
      [lifecycle, failing].compact.each { |thread| thread.kill if thread.alive? }
    end

    it "never lets a newer run slip between a failure's lease update and its exception insert" do
      order = paid_checkout(1)
      payment = order.payments.order(:id).last
      payment.update_columns(provider_cancel_due_at: 5.minutes.ago, provider_cancel_attempts: 0)
      intent_statuses[payment.provider_payment_id] = "requires_payment_method"
      check = Commerce::ProviderCancelFollowUp.check(Payment.find(payment.id), at: Time.current)
      paused = Queue.new
      resume = Queue.new
      taker_pid = Queue.new
      allow(ReconciliationException).to receive(:create!).and_wrap_original do |original, *args, **kwargs|
        paused << backend_pid
        Timeout.timeout(10) { resume.pop }
        original.call(*args, **kwargs)
      end

      failing = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          Commerce::ProviderCancelFollowUp.failed!(Payment.find(payment.id), Stripe::RateLimitError.new("slow"),
            attempt: check.attempt, lease: check.lease)
        end
      end
      failing_pid = Timeout.timeout(10) { paused.pop }
      # A newer run, as if the failing one had stalled past its retry time,
      # reads the row and tries to claim it while the failure is mid-way.
      seen = Payment.find(payment.id)
      taker = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          taker_pid << backend_pid
          Commerce::ProviderCancelFollowUp.check(seen, at: 1.hour.from_now)
        end
      end
      # The claim waits in PostgreSQL on the failure's transaction.
      wait_until_blocked_by(Timeout.timeout(5) { taker_pid.pop }, failing_pid)
      resume << true
      failing.join(10)

      expect(taker.value).to be_nil
      expect(ReconciliationException.open.where(payment_id: payment.id, code: "provider_payment_cancel_failed").count).to eq(1)
      expect(payment.reload.provider_cancel_attempts).to eq(check.attempt)
    ensure
      resume&.push(true)
      [failing, taker].compact.each { |thread| thread.kill if thread.alive? }
    end

    it "fulfils, and never cancels, a payment whose webhook lands after the lookup and before the release" do
      order = lapse!(paid_checkout(1, quantity: 2))
      intent_id = payment_id(order)
      @after_retrieve = lambda do |payment|
        next unless payment.provider_payment_id == intent_id && !Thread.current[:late_webhook]

        Thread.new do
          Thread.current[:late_webhook] = true
          ActiveRecord::Base.connection_pool.with_connection do
            intent_statuses[intent_id] = "succeeded"
            late_webhook!(order)
          end
        end.join(10)
      end

      ExpireInventoryHoldsJob.perform_now(Time.current, concurrency: 1)

      expect(order.reload).to be_completed
      expect(order.tickets.count).to eq(2)
      expect(order.payments.last).to be_succeeded
      expect(order.reconciliation_exceptions).not_to exist
      expect(cancelled_ids).to be_empty
      expect(order.payments.last.provider_cancel_due_at).to be_nil
    end

    it "never oversells when a lapsed success races new buyers for the last tickets" do
      scarce = create(:ticket_type, event: event, price_cents: 2500, quantity_available: 2, max_per_order: 2)
      lapsed = lapse!(paid_checkout(0, quantity: 2, type: scarce))
      intent_statuses[payment_id(lapsed)] = "succeeded"

      outcomes = run_concurrently(3) do |index|
        if index.zero?
          ExpireInventoryHoldsJob.perform_now(Time.current, concurrency: 2)
        else
          paid_checkout(index, type: scarce)
        end
      end

      expect(outcomes.grep(ActiveRecord::Deadlocked)).to be_empty
      held = InventoryHold.current.where(ticket_type: scarce).sum(:quantity)
      expect(scarce.reload.quantity_sold + held).to be <= 2
      expect(Ticket.where(ticket_type: scarce).where.not(status: :cancelled).count).to be <= 2
      lapsed.reload
      expect(lapsed.payments.last).to be_succeeded
      # The captured payment is fulfilled, or released and queued for refund.
      unless lapsed.completed?
        expect(lapsed.reconciliation_exceptions.pluck(:code)).to include("late_payment_success_after_hold_expiry")
      end
    end
  end

  describe "event lock accounting" do
    it "takes the event lock once for a paid checkout and not at all to resume an unpaid intent" do
      order = nil
      create_lock = event_lock_usage { order = paid_checkout(1) }
      resume_lock = event_lock_usage { Commerce::PaymentRecovery.call(order: Order.find(order.id)) }
      expire_lock = event_lock_usage { Commerce::OrderLifecycle.expire!(lapse!(Order.find(order.id))) }

      expect(create_lock[:transactions]).to eq(1)
      expect(resume_lock[:transactions]).to eq(0)
      expect(expire_lock[:transactions]).to eq(1)
      expect(expire_lock[:provider_calls_inside]).to eq(0)
      expect(order.reload).to be_expired
    end
  end

  it "prints the event lock profile", if: ENV["EVENT_LOCK_PROFILE"] do
    rtt = Float(ENV.fetch("EVENT_LOCK_PROFILE_RTT_MS", "1.05")) / 1000
    latency = Float(ENV.fetch("EVENT_LOCK_PROFILE_STRIPE_MS", "280")) / 1000
    rows = {}
    # Warm up: the first checkout also loads table schemas.
    Commerce::PaymentRecovery.call(order: paid_checkout(900))
    lapse!(paid_checkout(901))
    ExpireInventoryHoldsJob.perform_now(Time.current)
    with_simulated_rtt(rtt) do
      order = nil
      rows["paid create"] = event_lock_usage { order = paid_checkout(1) }
      rows["payment_resume (unpaid)"] = event_lock_usage { Commerce::PaymentRecovery.call(order: Order.find(order.id)) }
      lapse!(Order.find(order.id))
      rows["expire one order"] = event_lock_usage { Commerce::OrderLifecycle.expire!(Order.find(order.id)) }
    end
    puts "\nEvent lock per step (requested RTT #{(rtt * 1000).round(2)} ms, effective #{effective_rtt_ms} ms):"
    rows.each do |name, usage|
      puts format("  %-26s transactions %d  statements %3d  locked %6.1f ms", name, usage[:transactions],
        usage[:statements], usage[:seconds] * 1000)
    end
    per_checkout = rows["paid create"][:statements] + rows["payment_resume (unpaid)"][:statements]
    puts format("  Event-locked statements per paid checkout (create + one resume): %d", per_checkout)

    @stripe_latency = latency
    buyers = Integer(ENV.fetch("EVENT_LOCK_PROFILE_BUYERS", "8"))
    per_buyer = Integer(ENV.fetch("EVENT_LOCK_PROFILE_CHECKOUTS", "6"))
    latencies = Queue.new
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    results = with_simulated_rtt(rtt) do
      run_concurrently(buyers, timeout: 300) do |index|
        per_buyer.times do |round|
          began = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          order = paid_checkout((index * 100) + round)
          Commerce::PaymentRecovery.call(order: Order.find(order.id))
          latencies << (Process.clock_gettime(Process::CLOCK_MONOTONIC) - began)
        end
      end
    end
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    samples = Array.new(latencies.size) { latencies.pop }.sort
    expect(Array(results).grep(Exception)).to be_empty
    expect(samples.size).to eq(buyers * per_buyer)
    puts format("\nPaid checkout + resume, %d buyers x %d, Stripe %d ms, effective RTT %.2f ms: " \
      "%.1f checkouts/s, p50 %d ms, p95 %d ms", buyers, per_buyer, latency * 1000, effective_rtt_ms,
      samples.size / elapsed, samples[samples.size / 2] * 1000, samples[(samples.size * 0.95).ceil - 1] * 1000)

    lapsed = Integer(ENV.fetch("EVENT_LOCK_PROFILE_EXPIRIES", "24"))
    orders = lapsed.times.map { |index| lapse!(paid_checkout(10_000 + index)) }
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    with_simulated_rtt(rtt) { ExpireInventoryHoldsJob.perform_now(Time.current) }
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    expired = Order.where(id: orders.map(&:id), status: :expired).count
    puts format("Expiry job, %d lapsed paid orders, Stripe %d ms per call, effective RTT %.2f ms: " \
      "%.1f s, %.1f orders/s, about %d per 45 s run\n", expired, latency * 1000, effective_rtt_ms, elapsed,
      expired / elapsed, (expired / elapsed * 45).floor)
  end

  def late_webhook!(order)
    payment = order.payments.order(:id).last
    Commerce::OrderLifecycle.complete!(Order.find(order.id), payment: Payment.find(payment.id),
      provider_amount_cents: payment.amount_cents, provider_currency: "usd", late_completion: true,
      provider_lookup: { provider_object_id: payment.provider_payment_id, livemode: false })
  end

  # Claims the order for a waitlist offer, so its cancel locks the organization first.
  def waitlist_order(order)
    entry = create(:waitlist_entry, event: event, ticket_type: ticket_type, status: :offered)
    offer = create(:waitlist_offer, waitlist_entry: entry, event: event, ticket_type: ticket_type)
    offer.update_columns(status: WaitlistOffer.statuses.fetch("claimed"), claimed_at: Time.current, order_id: order.id)
    order
  end

  def live_payment!(order)
    Payment.where(order_id: order.id).update_all(provider_environment: "live")
    allow_any_instance_of(SiteSetting).to receive(:can_enable_live?).and_return(true)
    order
  end

  def schedule_fee_change!
    admin = User.find_by(email: "fee-admin@example.invalid") || create(:user, :admin, email: "fee-admin@example.invalid")
    PlatformCapabilityReviews::Manager.quick_approve!(capability: "policy_register", actor: admin) unless
      PlatformCapabilities.active_approval("policy_register")
    settings = SiteSetting.instance
    attributes = { service_fee_percent: settings.service_fee_percent.to_d + 1 }
    FeeChange.schedule!(settings: settings, attributes: attributes, actor: admin, future_terms_approved: true,
      effective_at: (settings.fee_notice_days + 1).days.from_now,
      approved_registry_digest: FeeChange.proposed_registry_digest(settings: settings, attributes: attributes))
  end

  def make_fee_change_due!(change)
    FeeChange.where(id: change.id).update_all(effective_at: 1.minute.ago)
    PlatformCapabilityReview.where(id: change.preapproval_id).update_all(effective_at: 1.minute.ago)
  end

  # Pauses PaymentRecovery (on a thread flagged :latch_recovery) inside its
  # second order-only lock, just before the policy reads.
  def latch_recovery_inside_order_only_lock(inside, proceed)
    allow_any_instance_of(Event).to receive(:sales_open?).and_wrap_original do |original, *args, **options|
      if Thread.current[:latch_recovery] && Commerce::OrderLifecycle.order_only_lock_held?
        Thread.current[:latch_recovery] = false
        inside << true
        Timeout.timeout(15) { proceed.pop }
      end
      original.call(*args, **options)
    end
  end

  def wait_until_blocked(pid)
    Timeout.timeout(5) do
      sleep 0.02 until ActiveRecord::Base.connection.select_value("SELECT cardinality(pg_blocking_pids(#{pid.to_i}))").to_i.positive?
    end
  end

  # Waits until PostgreSQL reports `pid` waiting on a lock held by `blocker`.
  def wait_until_blocked_by(pid, blocker)
    Timeout.timeout(5) do
      sleep 0.02 until ActiveRecord::Base.connection
        .select_value("SELECT #{blocker.to_i} = ANY(pg_blocking_pids(#{pid.to_i}))")
    end
  end

  def backend_pid = ActiveRecord::Base.connection.raw_connection.backend_pid

  # Statements this thread ran while holding only an order lock.
  def order_only_lock_statements
    thread = Thread.current
    statements = []
    callback = lambda do |*, payload|
      next unless Thread.current == thread && Commerce::OrderLifecycle.order_only_lock_held?
      next if payload[:name] == "SCHEMA"

      statements << payload[:sql].to_s.squish
    end
    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { yield }
    statements
  end

  # Reads; row locks on the order and its payments only; payment bookkeeping.
  # Nothing that locks or writes a row ranked above the order, or inserts a
  # row referencing one (an audit naming an organization).
  def order_only_statement_allowed?(sql)
    return true if sql.match?(/\A(BEGIN|COMMIT|ROLLBACK|SAVEPOINT|RELEASE SAVEPOINT|ROLLBACK TO SAVEPOINT)\b/)
    return sql.match?(/\ASELECT .* FROM "(orders|payments)" .*FOR UPDATE\z/) if sql.match?(/\bFOR (NO KEY )?(UPDATE|SHARE)\b|\bFOR KEY SHARE\b/)
    return true if sql.start_with?("SELECT ")

    sql.match?(/\A(UPDATE "payments"|INSERT INTO "reconciliation_exceptions")/)
  end

  # Event-locked transactions this thread ran in the block, the statements
  # inside them (the lock itself through COMMIT) and the time held.
  def event_lock_usage
    thread = Thread.current
    usage = { transactions: 0, statements: 0, seconds: 0.0, provider_calls_inside: 0 }
    locked_at = nil
    callback = lambda do |*, payload|
      next unless Thread.current == thread
      next if payload[:name] == "SCHEMA" || payload[:cached]

      sql = payload[:sql].to_s
      now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      if locked_at
        usage[:statements] += 1
        if sql.match?(END_SQL)
          usage[:seconds] += now - locked_at
          locked_at = nil
        end
      elsif sql.match?(EVENT_LOCK_SQL)
        usage[:transactions] += 1
        usage[:statements] += 1
        locked_at = now
      end
    end
    @on_provider_call = -> { usage[:provider_calls_inside] += 1 if locked_at && Thread.current == thread }
    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { yield }
    usage
  ensure
    @on_provider_call = nil
  end

  # Adds a database round trip after every statement, on every thread, as
  # Render -> Neon does (the statement's locks are held meanwhile). Records
  # the delay actually slept: timer coalescing can make short sleeps longer.
  def with_simulated_rtt(seconds, &)
    @rtt_samples ||= Queue.new
    callback = lambda do |*|
      began = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      sleep seconds
      @rtt_samples << (Process.clock_gettime(Process::CLOCK_MONOTONIC) - began)
    end
    ActiveSupport::Notifications.subscribed(callback, "sql.active_record", &)
  end

  def effective_rtt_ms
    samples = Array.new(@rtt_samples.size) { @rtt_samples.pop }
    samples.empty? ? 0 : (samples.sum / samples.size * 1000).round(2)
  end

  def run_concurrently(count, timeout: 30)
    ready = Queue.new
    start = Queue.new
    results = Queue.new
    threads = count.times.map do |index|
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          ready << true
          start.pop
          results << yield(index)
        rescue StandardError => e
          results << e
        end
      end
    end
    Timeout.timeout(timeout) do
      count.times { ready.pop }
      count.times { start << true }
      threads.each(&:join)
      count.times.map { results.pop }
    end
  ensure
    threads&.each { |thread| thread.kill if thread.alive? }
  end

  def clean_test_data
    unless Rails.env.test? && ActiveRecord::Base.connection_db_config.database.end_with?("_test")
      raise "Isolated test database required"
    end
    # TRUNCATE would delete another run's fixtures if two runs share this
    # database (CI gives each worker its own; local runs may not).
    own = ActiveRecord::Base.connection_pool.connections.map { |connection| connection.raw_connection.backend_pid }
    others = ActiveRecord::Base.connection.select_value(<<~SQL.squish)
      SELECT count(*) FROM pg_stat_activity
      WHERE datname = current_database() AND backend_type = 'client backend' AND pid NOT IN (#{own.join(",")})
    SQL
    raise "Another session is using #{ActiveRecord::Base.connection_db_config.database}; use a dedicated DATABASE_URL" if others.positive?

    connection = ActiveRecord::Base.connection
    connection.execute("SET lock_timeout = '5s'")
    connection.execute(<<~SQL)
      TRUNCATE TABLE audit_logs, audit_write_failures, users, organizer_profiles, events, site_settings, webhook_events,
        checkout_attempts, public_cache_generations
      RESTART IDENTITY CASCADE
    SQL
  ensure
    connection&.execute("SET lock_timeout = 0")
  end
end

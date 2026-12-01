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
      OpenStruct.new(id: payment.provider_payment_id, amount: payment.amount_cents, currency: payment.currency,
        livemode: false, status: status, amount_received: status == "succeeded" ? payment.amount_cents : 0,
        client_secret: "#{payment.provider_payment_id}_secret",
        allowed_payment_method_types: ["card"], payment_method_types: ["card"])
    end
    allow(StripeService).to receive(:cancel_payment_intent) do |intent_id, **|
      provider_called
      sleep stripe_latency
      cancelled_ids << intent_id
      OpenStruct.new(id: intent_id, status: "canceled")
    end
    allow(EmailService).to receive(:send_order_confirmation_async)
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
  end

  describe "the expiry job" do
    it "expires each order and cancels each payment once when two runs overlap" do
      orders = 6.times.map { |index| lapse!(paid_checkout(index)) }

      run_concurrently(2) { ExpireInventoryHoldsJob.perform_now(Time.current, concurrency: 3) }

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
    with_simulated_rtt(rtt) do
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
    raise "Isolated test database required" unless ActiveRecord::Base.connection_db_config.database.end_with?("_test")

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

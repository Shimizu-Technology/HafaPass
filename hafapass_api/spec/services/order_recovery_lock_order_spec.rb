# frozen_string_literal: true

require "rails_helper"

# Two-connection lock-order proof for OrderRecoveryRequestJob against
# GuestPurchaseRecovery (docs/LOCKING.md).
#
# GuestPurchaseRecovery takes organization (FOR NO KEY UPDATE) -> event (FOR UPDATE)
# -> order (FOR UPDATE). Previously, OrderRecoveryController locked the order first
# and then inserted a MessageDelivery whose event_id FK took event FOR KEY SHARE,
# forming a deadlock cycle whenever the two overlapped. OrderRecoveryRequestJob now
# locks involved events (FOR KEY SHARE, Rank 2) before orders (FOR UPDATE, Rank 3),
# so both overlap directions serialize cleanly without deadlock.
RSpec.describe "Order recovery lock order", :non_transactional do
  self.use_transactional_tests = false

  RACE_LOCK_TIMEOUT = "8s"
  RACE_DEADLINE_SECONDS = 15

  def clean_test_data
    unless Rails.env.test? && ActiveRecord::Base.connection_db_config.database.end_with?("_test")
      raise "Isolated test database required"
    end

    ActiveRecord::Base.connection.execute(<<~SQL)
      TRUNCATE TABLE audit_logs, audit_write_failures, message_deliveries, organizations, users, organizer_profiles, events, site_settings, webhook_events
      RESTART IDENTITY CASCADE
    SQL
  end

  before do
    raise "Concurrency fixtures require test" unless Rails.env.test?

    clean_test_data
  end

  after do
    clean_test_data
    expect(ActiveRecord::Base.connection_pool.stat[:busy]).to be <= 1
  end

  def wait_until_blocked(connection, pid)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + RACE_DEADLINE_SECONDS
    until connection.select_value("SELECT cardinality(pg_blocking_pids(#{pid.to_i}))").to_i.positive?
      raise "worker never blocked on expected lock" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

      sleep 0.02
    end
  end

  it "completes without deadlock when GuestPurchaseRecovery holds the event before OrderRecoveryRequestJob runs" do
    user = create(:user)
    order = create(:order, user: nil, buyer_email: "overlap@example.com", status: :completed)
    allow(ClerkIdentity).to receive(:verified_email_addresses).and_return(["overlap@example.com"])

    event_locked = Queue.new
    recovery_pid = Queue.new
    results = Queue.new

    allow_any_instance_of(Event).to receive(:lock!).and_wrap_original do |original, *args|
      result = original.call(*args)
      if Thread.current[:role] == :claim
        event_locked << true
        pid = recovery_pid.pop(timeout: RACE_DEADLINE_SECONDS) || raise("recovery worker never started")
        wait_until_blocked(Event.connection, pid)
      end
      result
    end

    claim_thread = Thread.new do
      Thread.current[:role] = :claim
      ActiveRecord::Base.connection_pool.with_connection(prevent_permanent_checkout: true) do |connection|
        connection.execute("SET lock_timeout = '#{RACE_LOCK_TIMEOUT}'")
        begin
          results << [:claim, GuestPurchaseRecovery.call(user: User.find(user.id))]
        ensure
          connection.execute("RESET lock_timeout")
        end
      end
    rescue StandardError => error
      results << [:claim, error]
    ensure
      ActiveRecord::Base.connection_pool.release_connection
    end

    recovery_thread = Thread.new do
      Thread.current[:role] = :recovery
      ActiveRecord::Base.connection_pool.with_connection(prevent_permanent_checkout: true) do |connection|
        event_locked.pop(timeout: RACE_DEADLINE_SECONDS) || raise("claim never locked event")
        recovery_pid << connection.select_value("SELECT pg_backend_pid()")
        connection.execute("SET lock_timeout = '#{RACE_LOCK_TIMEOUT}'")
        begin
          OrderRecoveryRequestJob.perform_now(email: "overlap@example.com")
          results << [:recovery, :committed]
        ensure
          connection.execute("RESET lock_timeout")
        end
      end
    rescue StandardError => error
      results << [:recovery, error]
    ensure
      ActiveRecord::Base.connection_pool.release_connection
    end

    [claim_thread, recovery_thread].each { |thread| thread.join(RACE_DEADLINE_SECONDS * 2) }
    outcome = Array.new(2) { results.pop(timeout: 1) }.compact.to_h

    expect(outcome.fetch(:claim)).to eq(recovered_orders_count: 1, recovered_tickets_count: 0)
    expect(outcome.fetch(:recovery)).to eq(:committed)
    expect(order.reload.user_id).to eq(user.id)
    expect(MessageDelivery.where(template: "order_recovery")).not_to exist
  ensure
    [claim_thread, recovery_thread].compact.each do |thread|
      thread.kill if thread.alive?
      thread.join(5)
    end
  end

  it "completes without deadlock when OrderRecoveryRequestJob holds event and order locks before GuestPurchaseRecovery runs" do
    user = create(:user)
    order = create(:order, user: nil, buyer_email: "reverse@example.com", status: :completed)
    allow(ClerkIdentity).to receive(:verified_email_addresses).and_return(["reverse@example.com"])

    order_locked = Queue.new
    claim_pid = Queue.new
    results = Queue.new

    allow(EmailService).to receive(:send_order_recovery_async).and_wrap_original do |original, *args, **kwargs|
      if Thread.current[:role] == :recovery
        order_locked << true
        pid = claim_pid.pop(timeout: RACE_DEADLINE_SECONDS) || raise("claim worker never started")
        wait_until_blocked(Order.connection, pid)
      end
      original.call(*args, **kwargs)
    end

    recovery_thread = Thread.new do
      Thread.current[:role] = :recovery
      ActiveRecord::Base.connection_pool.with_connection(prevent_permanent_checkout: true) do |connection|
        connection.execute("SET lock_timeout = '#{RACE_LOCK_TIMEOUT}'")
        begin
          OrderRecoveryRequestJob.perform_now(email: "reverse@example.com")
          results << [:recovery, :committed]
        ensure
          connection.execute("RESET lock_timeout")
        end
      end
    rescue StandardError => error
      results << [:recovery, error]
    ensure
      ActiveRecord::Base.connection_pool.release_connection
    end

    claim_thread = Thread.new do
      Thread.current[:role] = :claim
      ActiveRecord::Base.connection_pool.with_connection(prevent_permanent_checkout: true) do |connection|
        order_locked.pop(timeout: RACE_DEADLINE_SECONDS) || raise("recovery never locked order")
        claim_pid << connection.select_value("SELECT pg_backend_pid()")
        connection.execute("SET lock_timeout = '#{RACE_LOCK_TIMEOUT}'")
        begin
          results << [:claim, GuestPurchaseRecovery.call(user: User.find(user.id))]
        ensure
          connection.execute("RESET lock_timeout")
        end
      end
    rescue StandardError => error
      results << [:claim, error]
    ensure
      ActiveRecord::Base.connection_pool.release_connection
    end

    [recovery_thread, claim_thread].each { |thread| thread.join(RACE_DEADLINE_SECONDS * 2) }
    outcome = Array.new(2) { results.pop(timeout: 1) }.compact.to_h

    expect(outcome.fetch(:recovery)).to eq(:committed)
    expect(outcome.fetch(:claim)).to eq(recovered_orders_count: 1, recovered_tickets_count: 0)
    expect(order.reload.user_id).to eq(user.id)
    expect(MessageDelivery.where(template: "order_recovery", recipient: "reverse@example.com").count).to eq(1)
  ensure
    [recovery_thread, claim_thread].compact.each do |thread|
      thread.kill if thread.alive?
      thread.join(5)
    end
  end
end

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

  it "completes without deadlock when delayed multi-order list rendering overlaps a later recovery request" do
    older = create(:order, user: nil, buyer_email: "render-race@example.com", status: :completed, created_at: 2.days.ago)
    newer = create(:order, user: nil, buyer_email: "render-race@example.com", status: :completed, created_at: 1.hour.ago)
    expect(older.id).to be < newer.id
    GuestOrderAccess.issue!(older)
    GuestOrderAccess.issue!(newer)

    prior_delivery = create(:message_delivery,
      order: newer,
      event: newer.event,
      template: "order_recovery",
      recipient: "render-race@example.com",
      provider: "simulated",
      status: :queued,
      metadata: { "order_ids" => [newer.id, older.id] },
      created_at: 5.minutes.ago)

    render_started = Queue.new
    recovery_finished = Queue.new
    results = Queue.new
    render_issue_calls = 0
    render_credential_calls = 0

    allow(GuestOrderAccess).to receive(:issue!).and_wrap_original do |original, *args, **kwargs|
      render_issue_calls += 1 if Thread.current[:role] == :render
      original.call(*args, **kwargs)
    end

    allow(GuestOrderAccess).to receive(:credential_for).and_wrap_original do |original, *args, **kwargs|
      token = original.call(*args, **kwargs)
      if Thread.current[:role] == :render
        render_credential_calls += 1
        if render_credential_calls == 1
          # Hold the render path mid-way while a later OrderRecoveryRequestJob acquires
          # event + order locks and commits. Because rendering takes no order locks and
          # writes nothing to orders, there is no lock inversion or blocking.
          render_started << true
          recovery_finished.pop(timeout: RACE_DEADLINE_SECONDS) || raise("recovery worker never finished")
        end
      end
      token
    end

    render_thread = Thread.new do
      Thread.current[:role] = :render
      ActiveRecord::Base.connection_pool.with_connection(prevent_permanent_checkout: true) do |connection|
        connection.execute("SET lock_timeout = '#{RACE_LOCK_TIMEOUT}'")
        begin
          MessageDeliveryJob.perform_now(prior_delivery.id)
          results << [:render, :committed]
        ensure
          connection.execute("RESET lock_timeout")
        end
      end
    rescue StandardError => error
      results << [:render, error]
    ensure
      ActiveRecord::Base.connection_pool.release_connection
    end

    recovery_thread = Thread.new do
      Thread.current[:role] = :recovery
      ActiveRecord::Base.connection_pool.with_connection(prevent_permanent_checkout: true) do |connection|
        render_started.pop(timeout: RACE_DEADLINE_SECONDS) || raise("renderer never started")
        connection.execute("SET lock_timeout = '#{RACE_LOCK_TIMEOUT}'")
        begin
          OrderRecoveryRequestJob.perform_now(email: "render-race@example.com", request_id: "later-request")
          results << [:recovery, :committed]
        ensure
          connection.execute("RESET lock_timeout")
          recovery_finished << true
        end
      end
    rescue StandardError => error
      results << [:recovery, error]
    ensure
      ActiveRecord::Base.connection_pool.release_connection
    end

    [render_thread, recovery_thread].each { |thread| thread.join(RACE_DEADLINE_SECONDS * 2) }
    outcome = Array.new(2) { results.pop(timeout: 1) }.compact.to_h

    expect(outcome.fetch(:render)).to eq(:committed)
    expect(outcome.fetch(:recovery)).to eq(:committed)
    expect(render_issue_calls).to eq(0)

    prior_delivery.reload
    expect(prior_delivery).to be_sent
    html = prior_delivery.outbound_payload.fetch("html")
    expect(html.index(newer.reference)).to be < html.index(older.reference)
    tokens = html.scan(/#guest_token=([^"&]+)/).flatten.map { |t| CGI.unescape(t) }
    expect(tokens.map { |t| GuestOrderAccess.find(t) }).to contain_exactly(older, newer)
    expect(MessageDelivery.where(template: "order_recovery", recipient: "render-race@example.com").count).to eq(2)
  ensure
    [render_thread, recovery_thread].compact.each do |thread|
      thread.kill if thread.alive?
      thread.join(5)
    end
  end

  [
    ["single-order", false],
    ["multi-order list", true]
  ].each do |label, multi_order|
    it "completes without deadlock when DataRetention anonymizes the order during #{label} recovery delivery preparation" do
      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with("DATA_RETENTION_DESTRUCTIVE_ENABLED").and_return("true")
      SiteSetting.instance.update_columns(retention_purge_enabled: true)

      older = create(:order, user: nil, buyer_email: "retention-race@example.com", status: :completed, created_at: 2.days.ago)
      GuestOrderAccess.issue!(older)
      metadata = {}
      primary = older

      if multi_order
        newer = create(:order, user: nil, buyer_email: "retention-race@example.com", status: :completed, created_at: 1.hour.ago)
        GuestOrderAccess.issue!(newer)
        primary = newer
        metadata = { "order_ids" => [newer.id, older.id] }
      end

      delivery = create(:message_delivery,
        order: primary,
        event: primary.event,
        template: "order_recovery",
        recipient: "retention-race@example.com",
        provider: "simulated",
        status: :queued,
        metadata: metadata)

      order_locked = Queue.new
      delivery_locked = Queue.new
      retention_pid = Queue.new
      results = Queue.new
      rendered_tokens = Queue.new

      allow_any_instance_of(Order).to receive(:lock!).and_wrap_original do |original, *args|
        result = original.call(*args)
        if Thread.current[:role] == :retention && original.receiver.id == primary.id
          order_locked << true
          delivery_locked.pop(timeout: RACE_DEADLINE_SECONDS) || raise("renderer never locked delivery")
        end
        result
      end

      allow(EmailService).to receive(:prepare_delivery_payload).and_wrap_original do |original, *args, **kwargs|
        if Thread.current[:role] == :render
          # At this point MessageDeliveryJob holds the delivery row lock while
          # DataRetention holds the order lock and blocks on the delivery row.
          # Because recovery rendering takes no order row locks and writes nothing
          # to orders, preparation completes without deadlocking against retention.
          delivery_locked << true
          pid = retention_pid.pop(timeout: RACE_DEADLINE_SECONDS) || raise("retention worker never started")
          wait_until_blocked(Order.connection, pid)
        end
        payload = original.call(*args, **kwargs)
        if Thread.current[:role] == :render && payload.is_a?(Hash) && payload["html"].present?
          payload["html"].scan(/#guest_token=([^"&]+)/).flatten.each do |token|
            rendered_tokens << CGI.unescape(token)
          end
        end
        payload
      end

      retention_thread = Thread.new do
        Thread.current[:role] = :retention
        ActiveRecord::Base.connection_pool.with_connection(prevent_permanent_checkout: true) do |connection|
          retention_pid << connection.select_value("SELECT pg_backend_pid()")
          connection.execute("SET lock_timeout = '#{RACE_LOCK_TIMEOUT}'")
          begin
            results << [:retention, DataRetention.anonymize_order!(Order.find(primary.id))]
          ensure
            connection.execute("RESET lock_timeout")
          end
        end
      rescue StandardError => error
        results << [:retention, error]
      ensure
        ActiveRecord::Base.connection_pool.release_connection
      end

      render_thread = Thread.new do
        Thread.current[:role] = :render
        ActiveRecord::Base.connection_pool.with_connection(prevent_permanent_checkout: true) do |connection|
          order_locked.pop(timeout: RACE_DEADLINE_SECONDS) || raise("retention never locked order")
          connection.execute("SET lock_timeout = '#{RACE_LOCK_TIMEOUT}'")
          begin
            MessageDeliveryJob.perform_now(delivery.id)
            results << [:render, :committed]
          ensure
            connection.execute("RESET lock_timeout")
          end
        end
      rescue StandardError => error
        results << [:render, error]
      ensure
        ActiveRecord::Base.connection_pool.release_connection
      end

      [retention_thread, render_thread].each { |thread| thread.join(RACE_DEADLINE_SECONDS * 2) }
      outcome = Array.new(2) { results.pop(timeout: 1) }.compact.to_h

      expect(outcome.fetch(:retention)).to be(true)
      expect(outcome.fetch(:render)).to eq(:committed)

      primary.reload
      expect(primary.retention_anonymized_at).to be_present
      expect(primary.guest_access_revoked_at).to be_present

      tokens = []
      tokens << rendered_tokens.pop(true) until rendered_tokens.empty?
      expect(tokens).not_to be_empty
      expect(tokens.map { |t| GuestOrderAccess.find(t) }).not_to include(primary)
    ensure
      [retention_thread, render_thread].compact.each do |thread|
        thread.kill if thread.alive?
        thread.join(5)
      end
    end
  end
end

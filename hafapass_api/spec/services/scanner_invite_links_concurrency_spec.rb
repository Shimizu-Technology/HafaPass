# frozen_string_literal: true

require "rails_helper"

# Two-connection PostgreSQL concurrency specs for volunteer scanner invite links
# (docs/LOCKING.md). Verifies:
# 1. Concurrent joins hitting max_uses serialize cleanly with zero over-redemption.
# 2. Invite create/join/revoke paths (which lock organization FOR NO KEY UPDATE
#    and then event) never deadlock against event-first Commerce::OrderLifecycle
#    completion (which holds the event FOR NO KEY UPDATE and inserts an audit row
#    requiring organization FK FOR KEY SHARE).
RSpec.describe "Scanner invite link concurrency", :non_transactional do
  self.use_transactional_tests = false

  def clean_test_data
    unless Rails.env.test? && ActiveRecord::Base.connection_db_config.database.end_with?("_test")
      raise "Isolated test database required"
    end

    ActiveRecord::Base.connection.execute(<<~SQL)
      TRUNCATE TABLE event_scanner_invite_redemptions, event_scanner_invite_links, event_staff_assignments,
        scanner_devices, audit_logs, audit_write_failures, organizations, users, organizer_profiles, events,
        organization_invitation_dispatches, orders, payments, tickets, ticket_types, site_settings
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

  def run_concurrently(count)
    ready = Queue.new
    go = Queue.new
    results = Array.new(count)
    threads = count.times.map do |idx|
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do |conn|
          conn.execute("SET lock_timeout = '5s'")
          ready << idx
          go.pop
          results[idx] = begin
            [:ok, yield(idx)]
          rescue StandardError => e
            [:error, e]
          ensure
            conn.execute("RESET lock_timeout")
          end
        end
      end
    end

    count.times { ready.pop }
    count.times { go << true }
    threads.each(&:join)
    results
  end

  let(:owner) { create(:user) }
  let(:profile) { create(:organizer_profile, :verified, user: owner) }
  let(:organization) { profile.organization }
  let(:event) do
    create(:event, :published,
      organization: organization,
      organizer_profile: profile,
      starts_at: 1.hour.from_now,
      ends_at: 6.hours.from_now)
  end

  it "admits exactly one volunteer when two connections concurrently race on a max_uses: 1 link" do
    link, raw_token = ScannerInvites::Manager.create!(event: event, actor: owner, label: "Single slot", max_uses: 1)
    volunteers = [create(:user), create(:user)]

    outcomes = run_concurrently(2) do |idx|
      ScannerInvites::Manager.join!(token: raw_token, user: User.find(volunteers[idx].id))
    end

    successes = outcomes.select { |kind, _| kind == :ok }
    failures = outcomes.select { |kind, _| kind == :error }

    expect(successes.size).to eq(1)
    expect(failures.size).to eq(1)
    expect(failures.first.last).to be_a(ScannerInvites::Manager::UnprocessableError)
    expect(failures.first.last.message).to include("volunteer limit")

    expect(link.reload.uses_count).to eq(1)
    expect(link.redemptions.count).to eq(1)
    expect(event.event_staff_assignments.count).to eq(0)
    expect(organization.organization_memberships.where(user_id: volunteers.map(&:id))).not_to exist
  end

  it "admits exactly two volunteers when three connections race on a max_uses: 2 link" do
    link, raw_token = ScannerInvites::Manager.create!(event: event, actor: owner, label: "Two slots", max_uses: 2)
    volunteers = 3.times.map { create(:user) }

    outcomes = run_concurrently(3) do |idx|
      ScannerInvites::Manager.join!(token: raw_token, user: User.find(volunteers[idx].id))
    end

    expect(outcomes.count { |kind, _| kind == :ok }).to eq(2)
    expect(outcomes.count { |kind, _| kind == :error }).to eq(1)
    expect(link.reload.uses_count).to eq(2)
    expect(link.redemptions.count).to eq(2)
  end

  it "keeps concurrent double-taps by the same volunteer idempotent with one redemption" do
    link, raw_token = ScannerInvites::Manager.create!(event: event, actor: owner, label: "Double tap", max_uses: 1)
    volunteer = create(:user)

    outcomes = run_concurrently(2) do |_idx|
      ScannerInvites::Manager.join!(token: raw_token, user: User.find(volunteer.id))
    end

    expect(outcomes.map(&:first)).to eq([:ok, :ok])
    expect(outcomes.map { |_, res| res.fetch(:already_joined) }).to contain_exactly(false, true)
    expect(link.reload.uses_count).to eq(1)
    expect(link.redemptions.count).to eq(1)
  end

  it "serializes a volunteer join racing against organizer link revocation without deadlocking" do
    link, raw_token = ScannerInvites::Manager.create!(event: event, actor: owner, label: "Race revoke", max_uses: 5)
    volunteer = create(:user)

    outcomes = run_concurrently(2) do |idx|
      if idx == 0
        ScannerInvites::Manager.join!(token: raw_token, user: User.find(volunteer.id))
      else
        ScannerInvites::Manager.revoke_link!(link: EventScannerInviteLink.find(link.id), actor: User.find(owner.id))
      end
    end

    join_outcome, revoke_outcome = outcomes
    expect(revoke_outcome.first).to eq(:ok)
    expect(link.reload.status).to eq("revoked")

    if join_outcome.first == :ok
      expect(link.uses_count).to eq(1)
      expect(link.redemptions.count).to eq(1)
    else
      expect(join_outcome.last).to be_a(ScannerInvites::Manager::UnprocessableError)
      expect(link.uses_count).to eq(0)
      expect(link.redemptions.count).to eq(0)
    end
  end

  describe "lock-order safety against event-first commerce completion" do
    def expect_no_deadlock(outcome)
      expect(outcome.fetch(:holder)).to eq(:committed)
      expect(outcome.fetch(:worker)).not_to be_a(StandardError)
      outcome.fetch(:worker)
    end

    it "creates a link via OrganizationInvitationQuota while an order lifecycle holds the event and writes its org-FK audit" do
      outcome = race_against_event_audit(event: event, organization: organization) do
        ScannerInvites::Manager.create!(event: Event.find(event.id), actor: User.find(owner.id), label: "Race create")
      end
      link, raw_token = expect_no_deadlock(outcome)
      expect(link).to be_persisted
      expect(raw_token).to be_present
    end

    it "redeems a volunteer link while an order lifecycle holds the event and writes its org-FK audit" do
      _link, raw_token = ScannerInvites::Manager.create!(event: event, actor: owner, label: "Race join")
      volunteer = create(:user)

      outcome = race_against_event_audit(event: event, organization: organization) do
        ScannerInvites::Manager.join!(token: raw_token, user: User.find(volunteer.id))
      end
      result = expect_no_deadlock(outcome)
      expect(result.fetch(:already_joined)).to be(false)
      expect(result.fetch(:redemption)).to be_persisted
    end

    it "revokes a link and revokes a volunteer while an order lifecycle holds the event and writes its org-FK audit" do
      link, raw_token = ScannerInvites::Manager.create!(event: event, actor: owner, label: "Race revoke")
      volunteer = create(:user)
      redemption = ScannerInvites::Manager.join!(token: raw_token, user: volunteer).fetch(:redemption)

      revoke_vol_outcome = race_against_event_audit(event: event, organization: organization) do
        ScannerInvites::Manager.revoke_volunteer!(
          link: EventScannerInviteLink.find(link.id),
          redemption_id: redemption.id,
          actor: User.find(owner.id)
        )
      end
      expect_no_deadlock(revoke_vol_outcome)
      expect(redemption.reload).to be_status_revoked

      revoke_link_outcome = race_against_event_audit(event: event, organization: organization) do
        ScannerInvites::Manager.revoke_link!(
          link: EventScannerInviteLink.find(link.id),
          actor: User.find(owner.id)
        )
      end
      expect_no_deadlock(revoke_link_outcome)
      expect(link.reload).to be_status_revoked
    end

    it "completes a real pending checkout order concurrently with invite link creation without deadlocking" do
      ticket_type = create(:ticket_type, event: event, price_cents: 1000, quantity_available: 50)
      order = create(:order, :pending, event: event, total_cents: 1000, subtotal_cents: 1000, service_fee_cents: 0)
      create(:order_item, order: order, ticket_type: ticket_type, quantity: 1, unit_price_cents: 1000, subtotal_cents: 1000)
      create(:inventory_hold, order: order, event: event, ticket_type: ticket_type, quantity: 1, expires_at: 10.minutes.from_now)
      payment = create(:payment, order: order, amount_cents: 1000, status: :pending)

      event_locked = Queue.new
      worker_pid = Queue.new
      results = Queue.new

      # Pause Commerce::OrderLifecycle right after it locks the event (inside lock_event_context!)
      # until the invite worker is blocked waiting on the event lock, then let completion write its audit.
      allow(Commerce::OrderLifecycle).to receive(:lock_event_context!).and_wrap_original do |original, locked_order, **kwargs|
        result = original.call(locked_order, **kwargs)
        event_locked << true
        pid = worker_pid.pop(timeout: 15) || raise("invite worker never started")
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 15
        until ActiveRecord::Base.connection.select_value("SELECT cardinality(pg_blocking_pids(#{pid.to_i}))").to_i.positive?
          raise "invite worker never blocked on event" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

          sleep 0.02
        end
        result
      end

      commerce_thread = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection(prevent_permanent_checkout: true) do |conn|
          conn.execute("SET lock_timeout = '8s'")
          results << [:commerce, Commerce::OrderLifecycle.complete!(Order.find(order.id), payment: Payment.find(payment.id))]
        ensure
          conn.execute("RESET lock_timeout")
        end
      rescue StandardError => e
        results << [:commerce, e]
      ensure
        ActiveRecord::Base.connection_pool.release_connection
      end

      invite_thread = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection(prevent_permanent_checkout: true) do |conn|
          worker_pid << conn.select_value("SELECT pg_backend_pid()")
          event_locked.pop(timeout: 15) || raise("commerce never locked event")
          conn.execute("SET lock_timeout = '8s'")
          results << [:invite, ScannerInvites::Manager.create!(event: Event.find(event.id), actor: User.find(owner.id), label: "Live race")]
        ensure
          conn.execute("RESET lock_timeout")
        end
      rescue StandardError => e
        results << [:invite, e]
      ensure
        ActiveRecord::Base.connection_pool.release_connection
      end

      [commerce_thread, invite_thread].each { |t| t.join(30) }
      outcomes = Array.new(2) { results.pop(timeout: 1) }.to_h

      expect(outcomes.fetch(:commerce)).to eq(:completed)
      expect(outcomes.fetch(:invite)).to be_an(Array)
      expect(order.reload).to be_completed
      expect(event.event_scanner_invite_links.where(label: "Live race")).to exist
    end
  end
end

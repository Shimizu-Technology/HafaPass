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

  def run_concurrently(count, ready_timeout: 15)
    ready = Queue.new
    go = Queue.new
    results = Array.new(count)
    threads = count.times.map do |idx|
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do |conn|
          conn.execute("SET lock_timeout = '5s'")
          ready << [:ready, idx]
          signal = go.pop
          next unless signal == :go

          results[idx] = begin
            [:ok, yield(idx)]
          rescue StandardError => e
            [:error, e]
          ensure
            conn.execute("RESET lock_timeout")
          end
        end
      rescue StandardError => e
        ready << [:setup_error, idx, e]
      end
    end

    setup_errors = []
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + ready_timeout
    count.times do
      remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
      item = remaining.positive? ? ready.pop(timeout: remaining) : nil
      if item.nil?
        setup_errors << RuntimeError.new("Timed out waiting for concurrent worker readiness")
        break
      end
      setup_errors << item[2] if item[0] == :setup_error
    end

    if setup_errors.any?
      count.times { go << :abort }
      threads.each { |t| t.join(5) }
      raise setup_errors.first
    end

    count.times { go << :go }
    threads.each { |t| t.join(30) }
    results
  ensure
    go&.close
    threads&.each { |t| t.join(5) if t.alive? }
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

  describe "event staff invitation cancellation vs acceptance race" do
    before do
      allow(ClerkIdentity).to receive(:verified_email_addresses) do |clerk_id|
        email = User.find_by(clerk_id: clerk_id)&.email
        email ? [email] : []
      end
    end

    it "serializes under the organization lock so cancellation refuses when acceptance wins, preserving the redemption cascade boundary" do
      volunteer = create(:user, email: "race-cancel-accept@example.com")
      _link, raw_token = ScannerInvites::Manager.create!(event: event, actor: owner, label: "Race Cascade Gate")
      redemption = ScannerInvites::Manager.join!(token: raw_token, user: volunteer).fetch(:redemption)

      membership, invite_token = OrganizationTeam.invite!(
        organization: organization,
        email: volunteer.email,
        role: "scanner",
        actor: owner,
        event_assignment: { event: event, role: "scanner" },
        deliver: false
      )

      accept_locked_org = Queue.new
      revoke_pid = Queue.new
      results = Queue.new

      # Hold accept inside the organization lock until the cancellation thread is
      # blocked on the organization lock (proving cancellation took the org lock
      # before inspecting the membership), then let accept commit.
      allow(OrganizationInvitation).to receive(:accept_new!).and_wrap_original do |original, locked_membership, user:|
        accept_locked_org << true
        pid = revoke_pid.pop(timeout: 15) || raise("revoke worker never started")
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 15
        until ActiveRecord::Base.connection.select_value("SELECT cardinality(pg_blocking_pids(#{pid.to_i}))").to_i.positive?
          raise "revoke worker never blocked on organization lock" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

          sleep 0.02
        end
        original.call(locked_membership, user: user)
      end

      accept_thread = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection(prevent_permanent_checkout: true) do |conn|
          conn.execute("SET lock_timeout = '8s'")
          results << [:accept, [:ok, OrganizationInvitation.accept!(token: invite_token, user: User.find(volunteer.id))]]
        ensure
          conn.execute("RESET lock_timeout")
        end
      rescue StandardError => e
        results << [:accept, [:error, e]]
      ensure
        ActiveRecord::Base.connection_pool.release_connection
      end

      revoke_thread = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection(prevent_permanent_checkout: true) do |conn|
          revoke_pid << conn.select_value("SELECT pg_backend_pid()")
          accept_locked_org.pop(timeout: 15) || raise("accept never locked organization")
          conn.execute("SET lock_timeout = '8s'")
          results << [:revoke, [:ok, OrganizationTeam.revoke_event_invitation!(
            organization: Organization.find(organization.id),
            event: Event.find(event.id),
            membership_id: membership.id,
            actor: User.find(owner.id)
          )]]
        ensure
          conn.execute("RESET lock_timeout")
        end
      rescue StandardError => e
        results << [:revoke, [:error, e]]
      ensure
        ActiveRecord::Base.connection_pool.release_connection
      end

      [accept_thread, revoke_thread].each { |t| t.join(30) }
      outcomes = Array.new(2) { results.pop(timeout: 1) }.to_h

      expect(outcomes.fetch(:accept).first).to eq(:ok)
      expect(outcomes.fetch(:revoke).first).to eq(:error)
      expect(outcomes.fetch(:revoke).last).to be_a(OrganizationTeam::ConflictError)
      expect(outcomes.fetch(:revoke).last.message).to include("already accepted")

      # Membership, event assignment, and volunteer redemption stay active (never revoked bypassing cascade)
      expect(membership.reload).to be_status_active
      expect(event.event_staff_assignments.find_by!(user: volunteer, role: :scanner)).to be_status_active
      expect(redemption.reload).to be_status_active

      # Removing the member via OrganizationTeam.revoke! cascades cleanly to both assignment and redemption
      OrganizationTeam.revoke!(membership: membership, actor: owner)
      expect(membership.reload).to be_status_revoked
      expect(event.event_staff_assignments.find_by!(user: volunteer, role: :scanner)).to be_status_revoked
      expect(redemption.reload).to be_status_revoked
    end

    it "rejects acceptance cleanly when invitation cancellation acquires the organization lock first" do
      volunteer = create(:user, email: "race-revoke-first@example.com")
      membership, invite_token = OrganizationTeam.invite!(
        organization: organization,
        email: volunteer.email,
        role: "scanner",
        actor: owner,
        event_assignment: { event: event, role: "scanner" },
        deliver: false
      )

      revoke_locked_org = Queue.new
      accept_pid = Queue.new
      results = Queue.new

      allow(OrganizationInvitation).to receive(:revoke!).and_wrap_original do |original, locked_membership|
        revoke_locked_org << true
        pid = accept_pid.pop(timeout: 15) || raise("accept worker never started")
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 15
        until ActiveRecord::Base.connection.select_value("SELECT cardinality(pg_blocking_pids(#{pid.to_i}))").to_i.positive?
          raise "accept worker never blocked on organization lock" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

          sleep 0.02
        end
        original.call(locked_membership)
      end

      revoke_thread = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection(prevent_permanent_checkout: true) do |conn|
          conn.execute("SET lock_timeout = '8s'")
          results << [:revoke, [:ok, OrganizationTeam.revoke_event_invitation!(
            organization: Organization.find(organization.id),
            event: Event.find(event.id),
            membership_id: membership.id,
            actor: User.find(owner.id)
          )]]
        ensure
          conn.execute("RESET lock_timeout")
        end
      rescue StandardError => e
        results << [:revoke, [:error, e]]
      ensure
        ActiveRecord::Base.connection_pool.release_connection
      end

      accept_thread = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection(prevent_permanent_checkout: true) do |conn|
          accept_pid << conn.select_value("SELECT pg_backend_pid()")
          revoke_locked_org.pop(timeout: 15) || raise("revoke never locked organization")
          conn.execute("SET lock_timeout = '8s'")
          results << [:accept, [:ok, OrganizationInvitation.accept!(token: invite_token, user: User.find(volunteer.id))]]
        ensure
          conn.execute("RESET lock_timeout")
        end
      rescue StandardError => e
        results << [:accept, [:error, e]]
      ensure
        ActiveRecord::Base.connection_pool.release_connection
      end

      [revoke_thread, accept_thread].each { |t| t.join(30) }
      outcomes = Array.new(2) { results.pop(timeout: 1) }.to_h

      expect(outcomes.fetch(:revoke).first).to eq(:ok)
      expect(outcomes.fetch(:accept).first).to eq(:error)
      expect(outcomes.fetch(:accept).last).to be_a(OrganizationInvitation::InvitationError)
      expect(membership.reload).to be_status_revoked
      expect(event.event_staff_assignments.where(user: volunteer)).not_to exist
    end
  end
end

# frozen_string_literal: true

require "rails_helper"

# Two-connection concurrency specs for sponsor claim issuance. Each test proves
# lock ordering and contention using pg_blocking_pids. No sleep is an assertion.
RSpec.describe "Sponsors::ClaimService concurrency", :non_transactional do
  include ActiveSupport::Testing::TimeHelpers

  self.use_transactional_tests = false

  RACE_TIMEOUT = 15

  let(:event) { create(:event, :published, max_capacity: 100) }
  let(:organization) { event.organization }
  let(:type) { create(:ticket_type, event: event, name: "GA", price_cents: 5000, quantity_available: 20) }
  let(:sponsor) { organization.sponsors.create!(name: "Acme Corp") }
  let(:actor) { create(:user) }
  let(:package) do
    organization.sponsor_packages.create!(name: "Acme Pkg", sponsor: sponsor, event: event,
      claim_deadline_at: 3.days.from_now.change(usec: 0))
  end

  before do
    create(:organization_membership, organization: organization, user: actor, role: :manager)
    allow(Sponsors::PackageManager).to receive(:linking_enabled?).and_return(true)
    allow(LaunchCapabilities).to receive(:enabled?).and_call_original
    allow(LaunchCapabilities).to receive(:enabled?).with(:sponsor_public_claims, anything).and_return(true)
  end

  def hold_for(ticket_type = type, quantity: 10)
    hold = ticket_type.inventory_allocations.build
    InventoryAllocationManager.new(hold).save!(name: "Sponsor block", quantity: quantity, purpose: "sponsor")
    hold
  end

  def link_and_open!(*holds)
    mgr = Sponsors::PackageManager.new(SponsorPackage.find(package.id), actor: actor)
    holds.each { |hold| mgr.link!(hold) }
    mgr.open!
  end

  def create_claim_link!
    Sponsors::ClaimLinkManager.create!(SponsorPackage.find(package.id), actor: actor)
  end

  def claim(token, key:, recipients:)
    Sponsors::ClaimService.claim(raw_token: token, idempotency_key: key, recipients: recipients, lines: [])
  end

  def recipient(name, email, hold, qty)
    { name: name, email: email, lines: [{ allocation_id: hold.id, quantity: qty }] }
  end

  describe "competing last-unit claims" do
    it "one succeeds and the other gets not-enough-tickets" do
      hold = hold_for(quantity: 1)
      link_and_open!(hold)
      link = create_claim_link!
      token = link.raw_token

      results = Queue.new
      barrier = Queue.new
      t1 = nil
      t2 = nil

      t1 = Thread.new do
        Thread.current.report_on_exception = false
        ActiveRecord::Base.connection_pool.with_connection(prevent_permanent_checkout: true) do
          barrier.pop(timeout: RACE_TIMEOUT)
          results << [:t1, claim(token, key: "race-a", recipients: [recipient("Ana", "ana@test.com", hold, 1)])]
        end
      rescue StandardError => e
        results << [:t1, e]
      ensure
        ActiveRecord::Base.connection_pool.release_connection
      end

      t2 = Thread.new do
        Thread.current.report_on_exception = false
        ActiveRecord::Base.connection_pool.with_connection(prevent_permanent_checkout: true) do
          barrier.pop(timeout: RACE_TIMEOUT)
          results << [:t2, claim(token, key: "race-b", recipients: [recipient("Ben", "ben@test.com", hold, 1)])]
        end
      rescue StandardError => e
        results << [:t2, e]
      ensure
        ActiveRecord::Base.connection_pool.release_connection
      end

      barrier << :go
      barrier << :go
      [t1, t2].each do |t|
        expect(t.join(RACE_TIMEOUT * 2)).to eq(t), "Timed out waiting for competing claim worker thread"
      end

      outcomes = Array.new(2) { results.pop(timeout: 1) }.compact.to_h
      successes = outcomes.values.select { |v| v.is_a?(Sponsors::ClaimService::ClaimResult) }
      failures = outcomes.values.select { |v| v.is_a?(Sponsors::PackageManager::Invalid) }

      expect(successes.size).to eq(1)
      expect(failures.size).to eq(1)
      expect(failures.first.message).to include("not enough")
      expect(Order.where(source: "sponsor_claim").count).to eq(1)
    ensure
      [t1, t2].compact.each do |t|
        t.kill if t.alive?
        t.join(5)
      end
    end
  end

  describe "in-flight same key with live stale-worker lease takeover" do
    it "fences the stale worker during cleanup while successor B holds the live processing lease, then lets B issue once" do
      hold = hold_for(quantity: 5)
      link_and_open!(hold)
      link = create_claim_link!
      token = link.raw_token

      idempotency_key = "same-key-live-takeover"
      recipients_input = [recipient("Ana", "ana@test.com", hold, 1)]

      a_paused = Queue.new
      resume_a = Queue.new
      stale_result = Queue.new

      stale_service = Sponsors::ClaimService.new(
        raw_token: token, idempotency_key: idempotency_key,
        recipients: recipients_input, lines: []
      )

      # Pause stale worker A right after lease acquisition (before issuance transaction)
      allow(stale_service).to receive(:issue!).and_wrap_original do |orig, *args|
        a_paused << true
        resume_a.pop(timeout: RACE_TIMEOUT) || raise("never resumed stale worker A")
        orig.call(*args)
      end

      stale_thread = Thread.new do
        Thread.current.report_on_exception = false
        ActiveRecord::Base.connection_pool.with_connection(prevent_permanent_checkout: true) do
          stale_result << stale_service.call
        end
      rescue StandardError => e
        stale_result << e
      ensure
        ActiveRecord::Base.connection_pool.release_connection
      end

      expect(a_paused.pop(timeout: RACE_TIMEOUT)).to be(true)

      # Expire worker A's lease and let successor B acquire the processing lease, then pause B before completion
      claim_record = SponsorClaim.find_by!(sponsor_package_id: package.id)
      claim_record.update_columns(lease_expires_at: 5.minutes.ago)

      b_paused = Queue.new
      resume_b = Queue.new
      takeover_result = Queue.new

      takeover_service = Sponsors::ClaimService.new(
        raw_token: token, idempotency_key: idempotency_key,
        recipients: recipients_input, lines: []
      )

      allow(takeover_service).to receive(:issue!).and_wrap_original do |orig, *args|
        b_paused << true
        resume_b.pop(timeout: RACE_TIMEOUT) || raise("never resumed successor worker B")
        orig.call(*args)
      end

      takeover_thread = Thread.new do
        Thread.current.report_on_exception = false
        ActiveRecord::Base.connection_pool.with_connection(prevent_permanent_checkout: true) do
          takeover_result << takeover_service.call
        end
      rescue StandardError => e
        takeover_result << e
      ensure
        ActiveRecord::Base.connection_pool.release_connection
      end

      expect(b_paused.pop(timeout: RACE_TIMEOUT)).to be(true)

      b_state_before_a = SponsorClaim.find(claim_record.id)
      b_lease_digest = b_state_before_a.lease_owner_digest
      expect(b_state_before_a.status_processing?).to be(true)
      expect(b_lease_digest).to be_present

      # Resume stale worker A while B still owns the live processing lease.
      # A must fail lease ownership, run ClaimService's cleanup path, and leave B's lease untouched.
      resume_a << :go
      a_outcome = stale_result.pop(timeout: RACE_TIMEOUT)
      stale_thread.join(RACE_TIMEOUT)

      expect(a_outcome).to be_a(Sponsors::PackageManager::Invalid)
      expect(a_outcome.message).to include("lease expired")

      after_a_cleanup = SponsorClaim.find(claim_record.id)
      expect(after_a_cleanup.status_processing?).to be(true)
      expect(after_a_cleanup.lease_owner_digest).to eq(b_lease_digest)
      expect(Order.where(source: "sponsor_claim").count).to eq(0)

      # Release successor B so it completes and issues once
      resume_b << :go
      b_outcome = takeover_result.pop(timeout: RACE_TIMEOUT)
      takeover_thread.join(RACE_TIMEOUT)

      expect(b_outcome).to be_a(Sponsors::ClaimService::ClaimResult)
      expect(b_outcome.replayed).to be(false)
      expect(SponsorClaim.count).to eq(1)
      expect(claim_record.reload.status_completed?).to be(true)
      expect(claim_record.lease_owner_digest).to be_nil
      expect(claim_record.blind_receipt).to eq(b_outcome.blind_receipt)
      expect(Order.where(source: "sponsor_claim").count).to eq(1)
    ensure
      [stale_thread, takeover_thread].compact.each do |t|
        t.kill if t.alive?
        t.join(5)
      end
    end
  end

  describe "opposite cross-event input order (deadlock-free)" do
    it "both succeed concurrently on separate connections without deadlock" do
      event2 = create(:event, :published, organization: organization, max_capacity: 50)
      type2 = create(:ticket_type, event: event2, name: "VIP", price_cents: 10000, quantity_available: 10)
      hold1 = hold_for(type, quantity: 10)
      hold2 = hold_for(type2, quantity: 10)
      series = create(:event_series, organization: organization, events: [event, event2])

      pkg = organization.sponsor_packages.create!(name: "Cross Pkg", sponsor: sponsor, event_series: series,
        claim_deadline_at: 3.days.from_now.change(usec: 0))
      mgr = Sponsors::PackageManager.new(pkg, actor: actor)
      mgr.link!(hold1)
      mgr.link!(hold2)
      mgr.open!
      link = Sponsors::ClaimLinkManager.create!(SponsorPackage.find(pkg.id), actor: actor)
      token = link.raw_token

      contenders = [
        -> {
          claim(token, key: "order-a", recipients: [
            { name: "Ana", email: "ana@test.com", lines: [
              { allocation_id: hold1.id, quantity: 1 }, { allocation_id: hold2.id, quantity: 1 }
            ] }
          ])
        },
        -> {
          claim(token, key: "order-b", recipients: [
            { name: "Ben", email: "ben@test.com", lines: [
              { allocation_id: hold2.id, quantity: 1 }, { allocation_id: hold1.id, quantity: 1 }
            ] }
          ])
        }
      ]

      workers = []
      ApplicationRecord.transaction do
        # Hold the lower-ID event row lock so both contenders block at the contested lock
        first_event = [event, event2].min_by(&:id)
        first_event.lock!("FOR NO KEY UPDATE")
        observer = ApplicationRecord.connection
        owner_pid = observer.select_value("SELECT pg_backend_pid()").to_i
        seen_worker_pids = []

        contenders.each do |work|
          pids = Queue.new
          worker = Thread.new do
            Thread.current.report_on_exception = false
            ApplicationRecord.connection_pool.with_connection(prevent_permanent_checkout: true) do |conn|
              pids << conn.select_value("SELECT pg_backend_pid()").to_i
              work.call
            end
          ensure
            ApplicationRecord.connection_pool.release_connection
          end
          workers << worker
          worker_pid = pids.pop(timeout: RACE_TIMEOUT) || raise("worker never started")
          expect(worker_pid).not_to eq(owner_pid)
          expected_blockers = [owner_pid, *seen_worker_pids]
          deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + RACE_TIMEOUT
          blocking_pids = []
          until (blocking_pids = observer.select_values(
            "SELECT unnest(pg_blocking_pids(#{worker_pid.to_i}))"
          ).map(&:to_i)).any? { |pid| expected_blockers.include?(pid) }
            raise "Contender finished before blocking: #{worker.value.inspect}" unless worker.alive?
            raise "Timed out waiting for contender to block" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

            sleep 0.02
          end
          expect(blocking_pids).to include(owner_pid) if seen_worker_pids.empty?
          expect(blocking_pids & expected_blockers).not_to be_empty
          seen_worker_pids << worker_pid
        end
      end

      r1, r2 = workers.map { |w| Timeout.timeout(RACE_TIMEOUT) { w.value } }

      expect(r1).to be_a(Sponsors::ClaimService::ClaimResult)
      expect(r2).to be_a(Sponsors::ClaimService::ClaimResult)
      expect(r1.replayed).to be(false)
      expect(r2.replayed).to be(false)
      expect(Order.where(source: "sponsor_claim").count).to eq(4)
    ensure
      workers&.each do |w|
        w.kill if w.alive?
        w.join(5)
      end
    end
  end

  describe "unseen-key recovery racing same-key submit (deadlock-free)" do
    def wait_for_blocker!(observer, blocked_pid:, blocker_pid:, blocked_thread:)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + RACE_TIMEOUT
      loop do
        blocking_pids = observer.select_values(
          "SELECT unnest(pg_blocking_pids(#{blocked_pid.to_i}))"
        ).map(&:to_i)
        return blocking_pids if blocking_pids.include?(blocker_pid)

        raise "Blocked worker finished before waiting on unique index" unless blocked_thread.alive?
        raise "Timed out waiting for pid #{blocked_pid} to block on #{blocker_pid}" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

        sleep 0.02
      end
    end

    it "resolves cleanly without deadlock when submit wins the unique index while recovery holds the link lock" do
      hold = hold_for(quantity: 5)
      link_and_open!(hold)
      link = create_claim_link!
      token = link.raw_token
      key = "race-unseen-submit-wins"

      recovery_pid_q = Queue.new
      submit_pid_q = Queue.new
      recovery_locked = Queue.new
      resume_recovery = Queue.new
      submit_inserted = Queue.new
      resume_submit = Queue.new
      recovery_result = Queue.new
      submit_result = Queue.new
      recovery_thread = nil
      submit_thread = nil

      allow(Sponsors::ClaimService).to receive(:recheck_credential!).and_wrap_original do |orig, *args|
        if Thread.current[:race_role] == :recovery && !Thread.current[:race_paused] &&
            SponsorPackage.connection.open_transactions.positive?
          Thread.current[:race_paused] = true
          orig.call(*args)
          recovery_locked << true
          resume_recovery.pop(timeout: RACE_TIMEOUT) || raise("never resumed recovery")
        else
          orig.call(*args)
        end
      end

      allow(SponsorClaim).to receive(:create!).and_wrap_original do |orig, *args|
        if Thread.current[:race_role] == :submit && !Thread.current[:race_inserted]
          Thread.current[:race_inserted] = true
          record = orig.call(*args)
          submit_inserted << true
          resume_submit.pop(timeout: RACE_TIMEOUT) || raise("never resumed submit")
          record
        else
          orig.call(*args)
        end
      end

      recovery_thread = Thread.new do
        Thread.current.report_on_exception = false
        Thread.current[:race_role] = :recovery
        ActiveRecord::Base.connection_pool.with_connection(prevent_permanent_checkout: true) do |conn|
          recovery_pid_q << conn.select_value("SELECT pg_backend_pid()").to_i
          recovery_result << Sponsors::ClaimService.lookup(token, idempotency_key: key)
        end
      rescue StandardError => e
        recovery_result << e
      ensure
        ActiveRecord::Base.connection_pool.release_connection
      end

      recovery_pid = recovery_pid_q.pop(timeout: RACE_TIMEOUT) || raise("recovery worker never started")
      expect(recovery_locked.pop(timeout: RACE_TIMEOUT)).to be(true)

      submit_thread = Thread.new do
        Thread.current.report_on_exception = false
        Thread.current[:race_role] = :submit
        ActiveRecord::Base.connection_pool.with_connection(prevent_permanent_checkout: true) do |conn|
          submit_pid_q << conn.select_value("SELECT pg_backend_pid()").to_i
          submit_result << claim(token, key: key, recipients: [recipient("Ana", "ana@test.com", hold, 1)])
        end
      rescue StandardError => e
        submit_result << e
      ensure
        ActiveRecord::Base.connection_pool.release_connection
      end

      submit_pid = submit_pid_q.pop(timeout: RACE_TIMEOUT) || raise("submit worker never started")
      expect(submit_pid).not_to eq(recovery_pid)
      expect(submit_inserted.pop(timeout: RACE_TIMEOUT)).to be(true)

      resume_recovery << :go
      wait_for_blocker!(ApplicationRecord.connection, blocked_pid: recovery_pid, blocker_pid: submit_pid,
        blocked_thread: recovery_thread)

      resume_submit << :go

      [submit_thread, recovery_thread].each do |t|
        expect(t.join(RACE_TIMEOUT * 2)).to eq(t), "Timed out waiting for unseen-key race worker thread"
      end

      submit_outcome = submit_result.pop(timeout: 1)
      recovery_outcome = recovery_result.pop(timeout: 1)

      expect(submit_outcome).to be_a(Sponsors::ClaimService::ClaimResult)
      expect(submit_outcome.replayed).to be(false)
      expect(recovery_outcome).to be_a(Sponsors::ClaimService::LookupResult)
      expect(%w[processing completed]).to include(recovery_outcome.pending_attempt["status"])
      if recovery_outcome.pending_attempt["status"] == "completed"
        expect(recovery_outcome.pending_attempt["receipt"]).to eq(submit_outcome.blind_receipt)
      end
      expect(SponsorClaim.count).to eq(1)
      expect(SponsorClaim.first.status_completed?).to be(true)
      expect(Order.where(source: "sponsor_claim").count).to eq(1)
    ensure
      resume_recovery << :go
      resume_submit << :go
      [recovery_thread, submit_thread].compact.each do |t|
        t.kill if t.alive?
        t.join(5)
      end
    end

    it "resolves cleanly without deadlock when recovery tombstone wins the unique index while submit holds the link lock" do
      hold = hold_for(quantity: 5)
      link_and_open!(hold)
      link = create_claim_link!
      token = link.raw_token
      key = "race-unseen-recovery-wins"

      submit_pid_q = Queue.new
      recovery_pid_q = Queue.new
      submit_locked = Queue.new
      resume_submit = Queue.new
      recovery_inserted = Queue.new
      resume_recovery = Queue.new
      submit_result = Queue.new
      recovery_result = Queue.new
      submit_thread = nil
      recovery_thread = nil

      allow(Sponsors::ClaimService).to receive(:recheck_credential!).and_wrap_original do |orig, *args|
        if Thread.current[:race_role] == :submit && !Thread.current[:race_paused] &&
            SponsorPackage.connection.open_transactions.positive?
          Thread.current[:race_paused] = true
          orig.call(*args)
          submit_locked << true
          resume_submit.pop(timeout: RACE_TIMEOUT) || raise("never resumed submit")
        else
          orig.call(*args)
        end
      end

      allow(SponsorClaim).to receive(:create!).and_wrap_original do |orig, *args|
        if Thread.current[:race_role] == :recovery && !Thread.current[:race_inserted]
          Thread.current[:race_inserted] = true
          record = orig.call(*args)
          recovery_inserted << true
          resume_recovery.pop(timeout: RACE_TIMEOUT) || raise("never resumed recovery")
          record
        else
          orig.call(*args)
        end
      end

      submit_thread = Thread.new do
        Thread.current.report_on_exception = false
        Thread.current[:race_role] = :submit
        ActiveRecord::Base.connection_pool.with_connection(prevent_permanent_checkout: true) do |conn|
          submit_pid_q << conn.select_value("SELECT pg_backend_pid()").to_i
          submit_result << claim(token, key: key, recipients: [recipient("Ana", "ana@test.com", hold, 1)])
        end
      rescue StandardError => e
        submit_result << e
      ensure
        ActiveRecord::Base.connection_pool.release_connection
      end

      submit_pid = submit_pid_q.pop(timeout: RACE_TIMEOUT) || raise("submit worker never started")
      expect(submit_locked.pop(timeout: RACE_TIMEOUT)).to be(true)

      recovery_thread = Thread.new do
        Thread.current.report_on_exception = false
        Thread.current[:race_role] = :recovery
        ActiveRecord::Base.connection_pool.with_connection(prevent_permanent_checkout: true) do |conn|
          recovery_pid_q << conn.select_value("SELECT pg_backend_pid()").to_i
          recovery_result << Sponsors::ClaimService.lookup(token, idempotency_key: key)
        end
      rescue StandardError => e
        recovery_result << e
      ensure
        ActiveRecord::Base.connection_pool.release_connection
      end

      recovery_pid = recovery_pid_q.pop(timeout: RACE_TIMEOUT) || raise("recovery worker never started")
      expect(recovery_pid).not_to eq(submit_pid)
      expect(recovery_inserted.pop(timeout: RACE_TIMEOUT)).to be(true)

      resume_submit << :go
      wait_for_blocker!(ApplicationRecord.connection, blocked_pid: submit_pid, blocker_pid: recovery_pid,
        blocked_thread: submit_thread)

      resume_recovery << :go

      [recovery_thread, submit_thread].each do |t|
        expect(t.join(RACE_TIMEOUT * 2)).to eq(t), "Timed out waiting for unseen-key race worker thread"
      end

      recovery_outcome = recovery_result.pop(timeout: 1)
      submit_outcome = submit_result.pop(timeout: 1)

      expect(recovery_outcome).to be_a(Sponsors::ClaimService::LookupResult)
      expect(recovery_outcome.pending_attempt).to eq("status" => "not_issued")
      expect(submit_outcome).to be_a(Sponsors::ClaimService::ClaimConflict)
      expect(SponsorClaim.count).to eq(1)
      expect(SponsorClaim.first.status_rejected?).to be(true)
      expect(Order.where(source: "sponsor_claim").count).to eq(0)
    ensure
      resume_submit << :go
      resume_recovery << :go
      [submit_thread, recovery_thread].compact.each do |t|
        t.kill if t.alive?
        t.join(5)
      end
    end
  end
end

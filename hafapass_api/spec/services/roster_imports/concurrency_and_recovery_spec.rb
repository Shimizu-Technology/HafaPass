# frozen_string_literal: true

require "rails_helper"
require "tempfile"

RSpec.describe "RosterImports idempotency, fencing, locking, and concurrency" do
  let(:organization) { create(:organization) }
  let(:owner) { create(:user) }
  let(:manager) { create(:user) }
  let!(:owner_membership) { create(:organization_membership, organization: organization, user: owner, role: :owner, status: :active) }
  let!(:manager_membership) { create(:organization_membership, organization: organization, user: manager, role: :manager, status: :active) }
  let(:event) do
    create(
      :event,
      organization: organization,
      title: "Copa Concurrency 2027",
      status: :published,
      max_capacity: 500,
      starts_at: 10.days.from_now,
      ends_at: 10.days.from_now + 10.hours
    )
  end
  let(:athlete_type) do
    create(
      :ticket_type,
      event: event,
      name: "Athlete Comp",
      price_cents: 0,
      quantity_available: 100,
      visibility: :hidden,
      is_pass: false,
      max_per_buyer: nil
    )
  end
  let(:bulk_hold) do
    InventoryAllocation.create!(
      ticket_type: athlete_type,
      name: "Bulk Hold",
      purpose: "comps",
      quantity: 50
    )
  end
  let(:late_hold) do
    InventoryAllocation.create!(
      ticket_type: athlete_type,
      name: "Late Hold",
      purpose: "comps",
      quantity: 10
    )
  end
  let!(:roster_config) do
    RosterImports::ConfigurationManager.configure!(
      organization: organization,
      event: event,
      actor: owner,
      ticket_type_id: athlete_type.id,
      bulk_inventory_allocation_id: bulk_hold.id,
      late_inventory_allocation_id: late_hold.id
    )
  end

  def build_upload(content)
    tf = Tempfile.new(["roster-conc", ".csv"])
    tf.binmode
    tf.write(content)
    tf.rewind
    ActionDispatch::Http::UploadedFile.new(tempfile: tf, filename: "conc.csv", type: "text/csv")
  end

  def build_preview(csv)
    RosterImports::PreviewBuilder.call(
      organization: organization,
      event: event,
      actor: owner,
      uploaded_file: build_upload(csv),
      source_scope: "gi",
      mapping: { name_mode: "full", full_name_column: "0", email_column: "1", member_id_column: "2" },
      eligible_only_confirmed: true
    )
  end

  describe "idempotency, conflict detection, single active run, and context reuse" do
    it "replays exact commit & manual requests, conflicts on changed payload, enforces one active run, and proves OrderCreator reuses locked context with FOR UPDATE type lock" do
      csv = <<~CSV
        Full Name,Email,Member ID,Reg #
        Runner One,one@example.test,1001,G1001
        Runner Two,two@example.test,1002,G1002
      CSV
      preview = RosterImports::PreviewBuilder.call(
        organization: organization,
        event: event,
        actor: owner,
        uploaded_file: build_upload(csv),
        source_scope: "gi",
        mapping: { name_mode: "full", full_name_column: "0", email_column: "1", member_id_column: "2", registration_number_column: "3" },
        eligible_only_confirmed: true
      )

      first = RosterImports::CommitStarter.call(
        organization: organization,
        event: event,
        preview: preview,
        actor: owner,
        idempotency_key: "commit-key-1",
        expected_revision: preview.revision,
        enqueue: false
      )
      expect(first.replayed).to be(false)

      # Exact replay with same key + same payload returns same run
      replay = RosterImports::CommitStarter.call(
        organization: organization,
        event: event,
        preview: preview,
        actor: owner,
        idempotency_key: "commit-key-1",
        expected_revision: preview.revision,
        enqueue: false
      )
      expect(replay.replayed).to be(true)
      expect(replay.run.id).to eq(first.run.id)

      # Changed payload with same key -> 409 idempotency_conflict
      expect {
        RosterImports::CommitStarter.call(
          organization: organization,
          event: event,
          preview: preview,
          actor: owner,
          idempotency_key: "commit-key-1",
          expected_revision: preview.revision + 1,
          enqueue: false
        )
      }.to raise_error(RosterImports::CommitStarter::Error) { |e|
        expect(e.code).to eq("idempotency_conflict")
        expect(e.status).to eq(:conflict)
      }

      # Competing commit with a different key while run is active -> 409 active_run_exists
      expect {
        RosterImports::CommitStarter.call(
          organization: organization,
          event: event,
          preview: preview,
          actor: owner,
          idempotency_key: "commit-key-competing",
          expected_revision: preview.revision,
          enqueue: false
        )
      }.to raise_error(RosterImports::CommitStarter::Error) { |e|
        expect(e.code).to eq("active_run_exists")
        expect(e.status).to eq(:conflict)
      }

      # Capture SQL queries during CommitWorker to prove OrderCreator reuses locked event context
      # and acquires FOR UPDATE on ticket_types.
      sql_queries = []
      callback = lambda { |_name, _start, _finish, _id, payload| sql_queries << payload[:sql] if payload[:sql] }
      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
        RosterImports::CommitWorker.call(run_id: first.run.id)
      end

      expect(first.run.reload.status).to eq("completed")
      expect(first.run.issued_count).to eq(2)
      expect(sql_queries.any? { |q| q.include?('"ticket_types"') && q.include?("FOR UPDATE") }).to be(true)

      # Manual add: exact replay + conflict on changed payload
      m1 = RosterImports::ManualIssuer.call(
        organization: organization,
        event: event,
        actor: owner,
        idempotency_key: "manual-key-1",
        channel: "door",
        display_name: "Door Walkup",
        email: "walkup@example.test",
        member_id: "M9001"
      )
      expect(m1.outcome).to eq("issued")
      expect(m1.replayed).to be(false)

      m_replay = RosterImports::ManualIssuer.call(
        organization: organization,
        event: event,
        actor: owner,
        idempotency_key: "manual-key-1",
        channel: "door",
        display_name: "Door Walkup",
        email: "walkup@example.test",
        member_id: "M9001"
      )
      expect(m_replay.replayed).to be(true)
      expect(m_replay.order.id).to eq(m1.order.id)
      expect(late_hold.reload.issued_quantity).to eq(1)

      expect {
        RosterImports::ManualIssuer.call(
          organization: organization,
          event: event,
          actor: owner,
          idempotency_key: "manual-key-1",
          channel: "door",
          display_name: "Different Person",
          email: "other@example.test",
          member_id: "M9002"
        )
      }.to raise_error(RosterImports::ManualIssuer::Error) { |e|
        expect(e.code).to eq("idempotency_conflict")
        expect(e.status).to eq(:conflict)
      }
    end
  end

  describe "lost enqueue recovery, stale worker lease fencing, and RuntimeRecoveryJob" do
    it "recovers a lost-enqueue or crashed run via RuntimeRecoveryJob without duplicate draws and fences stale workers whose lease expired" do
      csv = <<~CSV
        Full Name,Email,Member ID,Reg #
        Recover One,r1@example.test,2001,G2001
        Recover Two,r2@example.test,2002,G2002
        Recover Three,r3@example.test,2003,G2003
      CSV
      preview = RosterImports::PreviewBuilder.call(
        organization: organization,
        event: event,
        actor: owner,
        uploaded_file: build_upload(csv),
        source_scope: "gi",
        mapping: { name_mode: "full", full_name_column: "0", email_column: "1", member_id_column: "2", registration_number_column: "3" },
        eligible_only_confirmed: true
      )

      # Simulate lost enqueue (enqueue: false)
      started = RosterImports::CommitStarter.call(
        organization: organization,
        event: event,
        preview: preview,
        actor: owner,
        idempotency_key: "recover-key-1",
        expected_revision: preview.revision,
        enqueue: false
      )
      run = started.run

      # Process row 1 then simulate worker crash leaving an expired lease on `running`
      RosterImports::CommitWorker.call(run_id: run.id, max_items: 1)
      expect(run.reload.issued_count).to eq(1)
      expect(bulk_hold.reload.issued_quantity).to eq(1)

      # Simulate a stale worker whose lease expired while waiting before acquiring the event lock!
      run.update_columns(
        status: "running",
        lease_token: "stale-worker-token",
        lease_epoch: 5,
        lease_expires_at: 2.minutes.from_now
      )
      stale_worker_ran_hook = false
      RosterImports::CommitWorker.call(
        run_id: run.id,
        before_item_lock: lambda do |_item_id, _token, _epoch|
          # Expire and take over the lease BEFORE the stale worker acquires the row/event lock!
          stale_worker_ran_hook = true
          RosterCommitRun.where(id: run.id).update_all(
            lease_token: "newer-worker-token",
            lease_epoch: 6,
            lease_expires_at: 1.minute.ago
          )
        end
      )
      # Stale worker wrote ZERO units, ZERO progress, ZERO finalization!
      expect(stale_worker_ran_hook).to be(false) # Even initial claim sees existing live lease and yields!

      # Now directly test mid-lock expiry by giving stale worker an expired lease right when claiming a new token
      run.update_columns(status: "running", lease_token: "expired-token", lease_epoch: 6, lease_expires_at: 1.minute.ago)
      hook_fired = false
      RosterImports::CommitWorker.call(
        run_id: run.id,
        before_item_lock: lambda do |_item_id, _token, _epoch|
          hook_fired = true
          # Another worker steals lease while this worker waited on lock
          RosterCommitRun.where(id: run.id).update_all(
            lease_token: "stolen-token",
            lease_epoch: 99,
            lease_expires_at: 5.minutes.from_now
          )
        end
      )
      expect(hook_fired).to be(true)
      # Stale worker MUST NOT have issued row 2, updated progress, or finalized!
      expect(bulk_hold.reload.issued_quantity).to eq(1)
      expect(run.reload.issued_count).to eq(1)
      expect(run.items.where(status: "issued").count).to eq(1)
      expect(run.status).to eq("running")

      # Now expire the stolen lease so RuntimeRecoveryJob discovers and re-enqueues it
      run.update_columns(lease_expires_at: 1.minute.ago)
      allow(RuntimeConfiguration).to receive(:solid_queue?).and_return(true)
      ActiveJob::Base.queue_adapter.enqueued_jobs.clear
      RuntimeRecoveryJob.perform_now
      enqueued_roster_jobs = ActiveJob::Base.queue_adapter.enqueued_jobs.select { |j| j[:job] == RosterCommitRunJob }
      expect(enqueued_roster_jobs.map { |j| j[:args] }).to include([run.id])

      # Execute recovered job -> finishes remaining 2 rows with zero duplicate draws on row 1!
      RosterCommitRunJob.perform_now(run.id)
      expect(run.reload.status).to eq("completed")
      expect(run.issued_count).to eq(3)
      expect(run.already_issued_count).to eq(0)
      expect(bulk_hold.reload.issued_quantity).to eq(3)
      expect(event.tickets.count).to eq(3)
    end
  end

  describe "two-connection PostgreSQL concurrency races", :non_transactional do
    self.use_transactional_tests = false

    let(:tight_late_hold) do
      InventoryAllocation.create!(
        ticket_type: athlete_type,
        name: "Tight Door Hold",
        purpose: "comps",
        quantity: 1
      )
    end

    it "serializes same-person concurrent manual adds to 1 ticket and 1 hold draw" do
      roster_config # ensure committed before spawning threads
      ready = Queue.new
      go = Queue.new
      results = Queue.new

      threads = %w[race-person-1 race-person-2].map do |key|
        Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do
            ready << true
            go.pop
            res = RosterImports::ManualIssuer.call(
              organization: organization,
              event: event,
              actor: owner,
              idempotency_key: key,
              channel: "door",
              display_name: "Same Person Race",
              email: "same@example.test",
              member_id: "RACE-MEM-1"
            )
            results << [:ok, res.outcome, res.ticket&.id]
          end
        rescue StandardError => e
          results << [:err, e.class.name, e.message]
        end
      end

      2.times { ready.pop }
      2.times { go << true }
      threads.each(&:join)

      outcomes = Array.new(2) { results.pop }
      expect(outcomes.map(&:first)).to eq(%i[ok ok])
      expect(outcomes.map { |o| o[1] }.sort).to eq(%w[already_issued issued])
      expect(outcomes.map(&:last).uniq.size).to eq(1)
      expect(late_hold.reload.issued_quantity).to eq(1)
      expect(event.tickets.count).to eq(1)
    end

    it "refuses issuance when staff permission is revoked while waiting on the event lock" do
      roster_config
      waiting_for_event = Queue.new
      release_event_lock = Queue.new
      manual_outcome = Queue.new

      # Connection 1 holds the Event lock while revoking the manager's membership
      holder = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          ActiveRecord::Base.transaction do
            Event.lock("FOR NO KEY UPDATE").find(event.id)
            waiting_for_event << true
            release_event_lock.pop
            manager_membership.reload.update!(status: :revoked)
          end
        end
      end

      waiting_for_event.pop

      worker = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          RosterImports::ManualIssuer.call(
            organization: organization,
            event: event,
            actor: manager,
            idempotency_key: "revoked-mid-wait",
            channel: "door",
            display_name: "Blocked Athlete",
            email: "blocked@example.test",
            before_event_lock: -> { release_event_lock << true }
          )
          manual_outcome << [:ok]
        end
      rescue RosterImports::ManualIssuer::Error => e
        manual_outcome << [:err, e.code, e.status]
      end

      holder.join
      worker.join

      expect(manual_outcome.pop).to eq([:err, "forbidden", :forbidden])
      expect(late_hold.reload.issued_quantity).to eq(0)
      expect(event.tickets.count).to eq(0)
    end

    it "handles two concurrent requests for the last hold unit with 1 issued, 0 spill, and 0 money effects" do
      roster_config.update!(late_inventory_allocation: tight_late_hold)
      ready = Queue.new
      go = Queue.new
      outcomes = Queue.new

      threads = [
        ["last-unit-1", "Athlete A", "a@example.test", "LAST-A"],
        ["last-unit-2", "Athlete B", "b@example.test", "LAST-B"]
      ].map do |key, name, email, mid|
        Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do
            ready << true
            go.pop
            res = RosterImports::ManualIssuer.call(
              organization: organization,
              event: event,
              actor: owner,
              idempotency_key: key,
              channel: "door",
              display_name: name,
              email: email,
              member_id: mid
            )
            outcomes << [:ok, res.outcome]
          end
        rescue RosterImports::ManualIssuer::Error => e
          outcomes << [:err, e.code, e.status]
        end
      end

      2.times { ready.pop }
      2.times { go << true }
      threads.each(&:join)

      collected = Array.new(2) { outcomes.pop }
      expect(collected).to contain_exactly([:ok, "issued"], [:err, "insufficient_hold_capacity", :conflict])
      expect(tight_late_hold.reload.issued_quantity).to eq(1)
      expect(tight_late_hold.remaining_quantity).to eq(0)
      expect(bulk_hold.reload.issued_quantity).to eq(0)
      expect(event.tickets.count).to eq(1)
      expect(event.orders.sum(:total_cents)).to eq(0)
      expect(Payment.where(order_id: event.orders.select(:id)).count).to eq(0)
    end
  end

  describe "SF1: paused run terminal expiry independent of destructive-purge dry-run and explicit cancel" do
    it "expires a paused run when its preview expires or at earlier of 7 days / issuance close even with ROSTER_IMPORT_PURGE_ENABLED off, unblocking new commits" do
      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with("ROSTER_IMPORT_PURGE_ENABLED").and_return(nil)
      expect(RosterImports::Config.purge_enabled?).to be(false)

      preview1 = build_preview("Full Name,Email,Member ID\nPaused Athlete 1,p1@example.test,SF1-1\nPaused Athlete 2,p2@example.test,SF1-2\n")
      run1 = RosterImports::CommitStarter.call(
        organization: organization,
        event: event,
        preview: preview1,
        actor: owner,
        idempotency_key: "sf1-paused-exp-1",
        expected_revision: preview1.revision,
        enqueue: false
      ).run

      # Pause run1 after issuing 0 tickets
      RosterImports::RunControl.pause!(organization: organization, event: event, run: run1, actor: owner, reason: "Hold check")
      expect(run1.reload.status).to eq("paused_operator")

      # Advance past preview1's 72h expiry while purge dry-run is OFF by default
      after_preview_expiry = preview1.expires_at + 1.hour
      purge_result = PurgeRosterImportsJob.perform_now(at: after_preview_expiry, event_id: event.id)
      expect(purge_result.dry_run).to be(true)
      expect(purge_result.purged_rows).to eq(0)
      expect(preview1.rows.count).to eq(2)
      expect(run1.reload.status).to eq("expired")
      expect(run1.failure_code).to eq("staging_expired")
      expect(run1.completed_at).to be_present

      # A fresh CSV upload and commit is NOT blocked
      preview2 = build_preview("Full Name,Email,Member ID\nFresh Athlete,fresh@example.test,SF1-FRESH\n")
      run2 = RosterImports::CommitStarter.call(
        organization: organization,
        event: event,
        preview: preview2,
        actor: owner,
        idempotency_key: "sf1-fresh-after-expiry",
        expected_revision: preview2.revision,
        enqueue: false
      ).run
      expect(run2.status).to eq("queued")

      # Also verify 7-day ceiling expires a paused run even if preview expires_at was extended beyond 7 days
      RosterImports::RunControl.pause!(organization: organization, event: event, run: run2, actor: owner, reason: "Long pause")
      preview2.update_columns(expires_at: 20.days.from_now, roster_deadline_at: 30.days.from_now)
      event.update_columns(starts_at: 25.days.from_now, ends_at: 25.days.from_now + 6.hours)
      expect(RosterImports::RunControl.expire_stale_runs!(at: run2.created_at + 6.days, event_id: event.id)).to eq(0)
      expect(run2.reload.status).to eq("paused_operator")
      expect(RosterImports::RunControl.expire_stale_runs!(at: run2.created_at + 7.days + 1.minute, event_id: event.id)).to eq(1)
      expect(run2.reload.status).to eq("expired")
      expect(run2.failure_code).to eq("run_expired")
    end

    it "allows authorized owner/manager to cancel a paused run cleanly, preserving already-issued tickets and unblocking future commits" do
      bulk_hold.update!(quantity: 2)
      preview1 = build_preview("Full Name,Email,Member ID\nIssued One,i1@example.test,CAN-1\nPending Two,i2@example.test,CAN-2\nPending Three,i3@example.test,CAN-3\n")
      run1 = RosterImports::CommitStarter.call(
        organization: organization,
        event: event,
        preview: preview1,
        actor: owner,
        idempotency_key: "sf1-cancel-1",
        expected_revision: preview1.revision,
        enqueue: false
      ).run

      # Exhausts bulk_hold (qty 2) on item 3 -> paused_stock
      expect(RosterImports::CommitWorker.call(run_id: run1.id)).to eq(:paused_stock)
      expect(run1.reload.issued_count).to eq(2)
      expect(run1.items.pending.count).to eq(1)

      cancelled = RosterImports::RunControl.cancel!(
        organization: organization,
        event: event,
        run: run1,
        actor: owner,
        reason: "Abandoning remainder"
      )
      expect(cancelled.status).to eq("cancelled")
      expect(cancelled.completed_at).to be_present
      expect(cancelled.issued_count).to eq(2)
      expect(cancelled.items.pending.count).to eq(1)
      expect(event.tickets.count).to eq(2)
      expect(AuditLog.where(action: "roster_issuance.commit_cancelled", auditable: run1)).to exist

      # Future commit on a new preview succeeds immediately
      bulk_hold.update!(quantity: 5)
      preview2 = build_preview("Full Name,Email,Member ID\nPending Three,i3@example.test,CAN-3\n")
      run2 = RosterImports::CommitStarter.call(
        organization: organization,
        event: event,
        preview: preview2,
        actor: owner,
        idempotency_key: "sf1-cancel-followup",
        expected_revision: preview2.revision,
        enqueue: false
      ).run
      expect(RosterImports::CommitWorker.call(run_id: run2.id)).to eq(:completed)
      expect(run2.reload.issued_count).to eq(1)
    end
  end

  describe "SF2: non-stock ticket-creation refusals record failed item with sanitized reason_code and stop retries" do
    it "records item failed with sanitized sales_closed when event sales are closed/suspended and prevents RuntimeRecoveryJob infinite retries" do
      preview = build_preview("Full Name,Email,Member ID\nSensitive Name,secret.athlete@example.test,SF2-CLOSED\n")
      run = RosterImports::CommitStarter.call(
        organization: organization,
        event: event,
        preview: preview,
        actor: owner,
        idempotency_key: "sf2-sales-closed",
        expected_revision: preview.revision,
        enqueue: false
      ).run

      # Organizer suspends/closes event sales mid-run
      event.update_columns(status: Event.statuses[:draft])

      result = RosterImports::CommitWorker.call(run_id: run.id)
      expect(result).to eq(:failed)

      run.reload
      item = run.items.first
      expect(run.status).to eq("failed")
      expect(run.failure_code).to eq("sales_closed")
      expect(run.failed_count).to eq(1)
      expect(run.completed_at).to be_present
      expect(item.status).to eq("failed")
      expect(item.reason_code).to eq("sales_closed")
      expect(item.processed_at).to be_present
      # Zero PII in failure message or audit metadata
      expect(run.failure_message).not_to include("Sensitive Name", "secret.athlete@example.test")
      audit = AuditLog.where(action: "roster_issuance.commit_failed", auditable: run).last
      expect(audit).to be_present
      expect(audit.metadata.to_json).not_to include("Sensitive Name", "secret.athlete@example.test")
      # Never picked up again by RuntimeRecoveryJob
      expect(RosterCommitRun.recoverable(Time.current + 1.hour)).not_to include(run)
    end

    it "records item failed with sanitized conflicting_required_waiver when a required waiver is injected mid-run" do
      preview = build_preview("Full Name,Email,Member ID\nWaiver Athlete,waiver.pii@example.test,SF2-WAIVER\n")
      run = RosterImports::CommitStarter.call(
        organization: organization,
        event: event,
        preview: preview,
        actor: owner,
        idempotency_key: "sf2-waiver-injected",
        expected_revision: preview.revision,
        enqueue: false
      ).run

      # Simulate a required waiver injected mid-run (e.g. out-of-band DB write bypassing AR validation)
      EventWaiver.new(
        event: event,
        title: "Injected Waiver",
        body: "Must sign",
        content_digest: Digest::SHA256.hexdigest("Must sign"),
        version: 1,
        active: true,
        required: true,
        ticket_type_ids: []
      ).save!(validate: false)

      expect(RosterImports::CommitWorker.call(run_id: run.id)).to eq(:failed)
      run.reload
      item = run.items.first
      expect(run.status).to eq("failed")
      expect(run.failure_code).to eq("conflicting_required_waiver")
      expect(run.failed_count).to eq(1)
      expect(item.status).to eq("failed")
      expect(item.reason_code).to eq("conflicting_required_waiver")
      expect(RosterCommitRun.recoverable(Time.current + 1.hour)).not_to include(run)
    end

    it "sanitizes generic CheckoutError exceptions without leaking PII and rolls back cleanly" do
      preview = build_preview("Full Name,Email,Member ID\nPII Person,pii.leak@example.test,SF2-ERR\n")
      run = RosterImports::CommitStarter.call(
        organization: organization,
        event: event,
        preview: preview,
        actor: owner,
        idempotency_key: "sf2-checkout-error",
        expected_revision: preview.revision,
        enqueue: false
      ).run

      allow(Commerce::OrderCreator).to receive(:call).and_raise(
        Commerce::OrderCreator::CheckoutError, "Refused for PII Person <pii.leak@example.test>"
      )

      expect(RosterImports::CommitWorker.call(run_id: run.id)).to eq(:failed)
      run.reload
      item = run.items.first
      expect(run.status).to eq("failed")
      expect(run.failure_code).to eq("checkout_refused")
      expect(run.failure_message).not_to include("PII Person", "pii.leak@example.test")
      expect(item.status).to eq("failed")
      expect(item.reason_code).to eq("checkout_refused")
      expect(event.orders.count).to eq(0)
      expect(RosterCommitRun.recoverable(Time.current + 1.hour)).not_to include(run)
    end
  end
end

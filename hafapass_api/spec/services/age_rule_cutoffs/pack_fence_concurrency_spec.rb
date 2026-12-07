# frozen_string_literal: true

require "rails_helper"
require "timeout"
require "digest"

# Two-connection concurrency coverage for the p1.07 fence. We follow the
# repo's latch-based pattern (short `lock_timeout` + `pg_blocking_pids`) so a
# contender is proven to wait on the committed-first transaction rather than
# a sleep heuristic. Each example cleans up after itself because
# NonTransactionalCleanup is enabled on :non_transactional specs.
RSpec.describe "p1.07 pack fence concurrency", :non_transactional do
  self.use_transactional_tests = false

  around do |example|
    previous = ENV["HAFAPASS_CHECKOUT_LOCK_TIMEOUT_MS"]
    ENV["HAFAPASS_CHECKOUT_LOCK_TIMEOUT_MS"] = "8000"
    example.run
  ensure
    ENV["HAFAPASS_CHECKOUT_LOCK_TIMEOUT_MS"] = previous
  end

  after do
    connection = ApplicationRecord.connection
    raise "Isolated test database required" unless connection.pool.db_config.database.end_with?("_test")

    connection.execute("TRUNCATE TABLE audit_logs, users, organizer_profiles, events, site_settings, checkout_attempts CASCADE")
  end

  let(:organizer) { create(:organizer_profile) }
  let(:organization) { organizer.organization }
  let(:seller) { organizer.user }

  def restricted_event(min_age: :all_ages)
    create(:event, :published, organizer_profile: organizer,
      age_restriction: min_age, starts_at: 30.minutes.from_now,
      ends_at: 5.hours.from_now,
      box_office_locations: [{ "name" => "Door", "admits_at_door" => true }])
  end

  def door_hold(event, ticket_type, quantity)
    hold = ticket_type.inventory_allocations.build
    InventoryAllocationManager.new(hold).save!(name: "Door", purpose: "box_office",
      sales_location: "Door", quantity: quantity)
    hold
  end

  # Matches spec/services/commerce/offline_cash_concurrency_spec.rb's pattern.
  # `lock` runs first in the outer transaction and acquires the contested
  # row-level lock. `contender` runs on a second connection; the yield body
  # optionally does additional work before the outer txn commits.
  def while_blocked(lock, contender)
    pids = Queue.new
    worker = nil
    ApplicationRecord.transaction do
      lock.call
      db = ApplicationRecord.connection
      owner_pid = db.select_value("SELECT pg_backend_pid()")
      worker = Thread.new do
        ApplicationRecord.connection_pool.with_connection do |connection|
          pids << connection.select_value("SELECT pg_backend_pid()")
          contender.call
        end
      end
      worker_pid = Timeout.timeout(3) { pids.pop }
      expect(worker_pid).not_to eq(owner_pid)
      Timeout.timeout(5) do
        until db.select_value(ApplicationRecord.sanitize_sql_array(
            ["SELECT ? = ANY(pg_blocking_pids(?))", owner_pid, worker_pid]))
          raise "Contender did not wait for the first transaction" unless worker.alive?

          Thread.pass
        end
      end
      yield if block_given?
    end
    Timeout.timeout(10) { worker.value }
  ensure
    worker&.join(10)
  end

  it "night age edit vs pass-inclusion update — committed cutoffs follow the locked pass links" do
    admission_event = restricted_event(min_age: :all_ages)
    selling_event = restricted_event(min_age: :all_ages)
    direct_type = create(:ticket_type, event: admission_event, quantity_available: 3)
    pass_type = create(:ticket_type, event: selling_event, is_pass: true)

    # Hold the admission event first. The pass-inclusion writer takes the
    # same event lock and will wait behind us.
    while_blocked(
      lambda { admission_event.lock!("FOR NO KEY UPDATE") },
      lambda do
        # Writer B: add pass_type as a child of admission_event.
        Passes::Locking.with_lock_retry do
          ActiveRecord::Base.transaction do
            organization.lock!("FOR KEY SHARE")
            events_to_lock = organization.events.where(id: [admission_event.id, selling_event.id]).to_a
            Passes::Locking.lock_events!(events_to_lock)
            TicketTypeIncludedEvent.create!(ticket_type: pass_type, included_event: admission_event)
          end
        end
      end
    )

    # After both commit, the editor runs its tightening. The lock_set must
    # now include selling_event because the pass link exists, and cutoff
    # rows must land for both direct and pass types.
    Passes::Locking.with_lock_retry do
      ActiveRecord::Base.transaction do
        organization.lock!("FOR KEY SHARE")
        pass_event_ids = AgeRuleCutoffs::PackFence.pass_selling_event_ids_for(admission_event.id)
        events_to_lock = organization.events.where(id: [admission_event.id, *pass_event_ids]).to_a
        locked_events = Passes::Locking.lock_events!(events_to_lock)
        rechecked = AgeRuleCutoffs::PackFence.pass_selling_event_ids_for(admission_event.id)
        if (rechecked - locked_events.map(&:id)).any?
          raise Passes::Locking::LockSetChanged, "grew"
        end
        affected = AgeRuleCutoffs::PackFence.affected_ticket_type_ids_for(admission_event.id).sort
        TicketType.where(id: affected).order(:id).lock.load
        admission_event.reload.update!(age_restriction: :eighteen_plus)
        AgeRuleCutoffs::Recorder.record_locked_edit!(
          event: admission_event.reload,
          previous_min_age: 0, current_min_age: 1,
          selling_ticket_type_ids: affected
        )
      end
    end

    rows = AgeRuleCutoff.where(admission_event_id: admission_event.id).order(:selling_ticket_type_id).to_a
    expect(rows.map(&:selling_ticket_type_id)).to contain_exactly(direct_type.id, pass_type.id)
    expect(rows).to all(have_attributes(provenance: "locked_edit", current_min_age: 18, previous_min_age: 0))
  end

  it "event age edit vs pack issue — issuing a pack blocks on the event lock held by the editor" do
    event = restricted_event
    type = create(:ticket_type, event: event, quantity_available: 3)
    door_hold(event, type, 3)

    while_blocked(
      lambda { event.lock!("FOR NO KEY UPDATE") },
      lambda do
        Commerce::OfflineCash::PackManager.issue!(event: event, seller: seller,
          device_id: SecureRandom.uuid, location: "Door",
          line_items: [{ ticket_type_id: type.id, quantity: 1 }])
      end
    )

    # After both transactions commit, the pack exists and a subsequent fence
    # check sees it.
    pack = OfflineCashPack.find_by(event: event)
    expect(pack).to be_present
    affected = AgeRuleCutoffs::PackFence.affected_ticket_type_ids_for(event.id)
    expect(AgeRuleCutoffs::PackFence.blocking_packs(event: event, affected_ticket_type_ids: affected)).to include(pack.id)
  end

  it "event age edit vs SyncSale upload — the upload blocks on the editor's event lock and lands post-commit" do
    event = restricted_event
    type = create(:ticket_type, event: event, quantity_available: 3, price_cents: 1700)
    door_hold(event, type, 3)
    pack = Commerce::OfflineCash::PackManager.issue!(event: event, seller: seller,
      device_id: SecureRandom.uuid, location: "Door",
      line_items: [{ ticket_type_id: type.id, quantity: 1 }])

    upload_key = "box-office-#{SecureRandom.uuid}"
    at = Time.current.iso8601(6)

    while_blocked(
      lambda { event.lock!("FOR NO KEY UPDATE") },
      lambda do
        Commerce::OfflineCash::SyncSale.call(pack: OfflineCashPack.find(pack.id), key: upload_key,
          parameters: { device_id: pack.device_id,
            line_items: [{ ticket_type_id: type.id, quantity: 1 }],
            occurred_at: at, tendered_cents: 2000, change_cents: 300 })
      end
    )

    # The upload committed after the editor released its lock.
    expect(Order.find_by(cash_sale_key: upload_key)).to be_present
  end

  it "event age edit vs Handoff — a handoff blocks on the editor's event lock" do
    event = restricted_event
    type = create(:ticket_type, event: event, quantity_available: 3)
    door_hold(event, type, 3)
    pack = Commerce::OfflineCash::PackManager.issue!(event: event, seller: seller,
      device_id: SecureRandom.uuid, location: "Door",
      line_items: [{ ticket_type_id: type.id, quantity: 1 }])
    empty_digest = Digest::SHA256.hexdigest("")

    while_blocked(
      lambda { event.lock!("FOR NO KEY UPDATE") },
      lambda do
        Commerce::OfflineCash::Handoff.call(pack: OfflineCashPack.find(pack.id),
          actor: seller, device_id: pack.device_id,
          journal_digest: empty_digest, journal_entries: [])
      end
    )

    expect(pack.reload.handoff_confirmed_at).to be_present
  end

  it "Handoff vs PackManager.void! — one serializes behind the other; neither double-releases stock" do
    event = restricted_event
    type = create(:ticket_type, event: event, quantity_available: 3)
    hold = door_hold(event, type, 3)
    pack = Commerce::OfflineCash::PackManager.issue!(event: event, seller: seller,
      device_id: SecureRandom.uuid, location: "Door",
      line_items: [{ ticket_type_id: type.id, quantity: 1 }])
    empty_digest = Digest::SHA256.hexdigest("")

    # Writer A: run the void inside the outer txn. Writer B's handoff waits
    # on the event lock the void takes. After the void commits the handoff
    # proceeds — it must not re-decrement reservations.
    while_blocked(
      lambda do
        event.lock!("FOR NO KEY UPDATE")
        Commerce::OfflineCash::PackManager.void!(pack, manager: seller, reason: "lost")
      end,
      lambda do
        Commerce::OfflineCash::Handoff.call(pack: OfflineCashPack.find(pack.id),
          actor: seller, device_id: pack.device_id,
          journal_digest: empty_digest, journal_entries: [])
      end
    )

    # Stock released exactly once: the void returned it.
    expect(hold.reload.offline_reserved_quantity).to eq(0)
    expect(pack.reload.voided_at).to be_present
    expect(pack.reload.handoff_confirmed_at).to be_present
  end
end

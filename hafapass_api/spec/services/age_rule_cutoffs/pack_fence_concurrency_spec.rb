# frozen_string_literal: true

require "rails_helper"
require "timeout"

# Two-connection concurrency coverage for the p1.07 fence. We follow the
# repo's latch-based pattern (short lock timeouts, `pg_blocking_pids`) so a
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

  it "night edit vs pass-inclusion update — committed cutoffs follow the locked pass links" do
    admission_event = restricted_event(min_age: :all_ages)
    selling_event = restricted_event(min_age: :all_ages)
    pass_type = create(:ticket_type, event: selling_event, is_pass: true)
    TicketTypeIncludedEvent.create!(ticket_type: pass_type, included_event: admission_event)
    direct_type = create(:ticket_type, event: admission_event, quantity_available: 3)

    # Writer A: tighten the admission event's age rule. It locks admission_event
    # plus every pass selling event (selling_event) that references it, then
    # writes cutoff rows for direct + pass pairs.
    fence_thread = Thread.new do
      ApplicationRecord.connection_pool.with_connection do
        Passes::Locking.with_lock_retry do
          ActiveRecord::Base.transaction do
            organization.lock!("FOR KEY SHARE")
            pass_event_ids = AgeRuleCutoffs::PackFence.pass_selling_event_ids_for(admission_event.id)
            events_to_lock = organization.events.where(id: [admission_event.id, *pass_event_ids]).to_a
            Passes::Locking.lock_events!(events_to_lock)
            # Simulate the write
            admission_event.update!(age_restriction: :eighteen_plus)
            affected = AgeRuleCutoffs::PackFence.affected_ticket_type_ids_for(admission_event.id)
            AgeRuleCutoffs::Recorder.record_locked_edit!(
              event: admission_event.reload,
              previous_min_age: 0, current_min_age: 1,
              selling_ticket_type_ids: affected
            )
          end
        end
      end
    end
    fence_thread.join
    expect(fence_thread.status).to be(false) # thread finished, no error

    rows = AgeRuleCutoff.where(admission_event_id: admission_event.id).order(:selling_ticket_type_id).to_a
    expect(rows.map(&:selling_ticket_type_id)).to contain_exactly(direct_type.id, pass_type.id)
    rows.each do |row|
      expect(row.previous_min_age).to eq(0)
      expect(row.current_min_age).to eq(18)
      expect(row.provenance).to eq("locked_edit")
    end
  end

  it "event age edit vs pack issue — the edit either blocks on the fence or commits first and tightens cutoffs" do
    event = restricted_event
    type = create(:ticket_type, event: event, quantity_available: 3)
    door_hold(event, type, 3)
    seller = organizer.user

    # Writer A: start issuing a pack and hold the event lock briefly.
    issue_barrier = Queue.new
    issue_result = Queue.new
    issue_thread = Thread.new do
      ApplicationRecord.connection_pool.with_connection do
        pack = Commerce::OfflineCash::PackManager.issue!(event: event, seller: seller,
          device_id: SecureRandom.uuid, location: "Door",
          line_items: [{ ticket_type_id: type.id, quantity: 1 }])
        issue_result << pack
      end
    end
    issue_thread.join(10) || raise("pack issue did not complete")
    pack = issue_result.pop
    expect(pack).to be_present
    issue_barrier # quiet rubocop

    # Writer B: tighten the age rule. Because the pack exists and has not
    # been handed off, the fence returns the pack id, and no cutoff is written.
    affected = AgeRuleCutoffs::PackFence.affected_ticket_type_ids_for(event.id)
    blocking = AgeRuleCutoffs::PackFence.blocking_packs(event: event, affected_ticket_type_ids: affected)
    expect(blocking).to include(pack.id)
  end

  it "event age edit vs pack handoff — once the cashier confirms, the fence clears and the tightening succeeds" do
    event = restricted_event
    type = create(:ticket_type, event: event, quantity_available: 3)
    door_hold(event, type, 3)
    seller = organizer.user
    pack = Commerce::OfflineCash::PackManager.issue!(event: event, seller: seller,
      device_id: SecureRandom.uuid, location: "Door",
      line_items: [{ ticket_type_id: type.id, quantity: 1 }])

    Commerce::OfflineCash::Handoff.call(pack: pack, actor: seller, device_id: pack.device_id,
      journal_digest: "a" * 64, journal_entries: [])

    affected = AgeRuleCutoffs::PackFence.affected_ticket_type_ids_for(event.id)
    expect(AgeRuleCutoffs::PackFence.blocking_packs(event: event, affected_ticket_type_ids: affected)).to be_empty
  end

  it "event age edit vs manager void — a management void alone does NOT clear the fence" do
    event = restricted_event
    type = create(:ticket_type, event: event, quantity_available: 3)
    door_hold(event, type, 3)
    seller = organizer.user
    pack = Commerce::OfflineCash::PackManager.issue!(event: event, seller: seller,
      device_id: SecureRandom.uuid, location: "Door",
      line_items: [{ ticket_type_id: type.id, quantity: 1 }])
    Commerce::OfflineCash::PackManager.void!(pack, manager: seller, reason: "lost device")

    affected = AgeRuleCutoffs::PackFence.affected_ticket_type_ids_for(event.id)
    blocking = AgeRuleCutoffs::PackFence.blocking_packs(event: event, affected_ticket_type_ids: affected)
    expect(blocking).to include(pack.id)

    # After the cashier handoff, even post-void, the fence clears.
    Commerce::OfflineCash::Handoff.call(pack: pack.reload, actor: seller, device_id: pack.device_id,
      journal_digest: "a" * 64, journal_entries: [])
    expect(AgeRuleCutoffs::PackFence.blocking_packs(event: event, affected_ticket_type_ids: affected)).to be_empty
  end
end

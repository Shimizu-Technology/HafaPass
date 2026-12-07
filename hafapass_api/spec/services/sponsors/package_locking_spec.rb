# frozen_string_literal: true

require "rails_helper"
require "timeout"

RSpec.describe Sponsors::PackageManager, :non_transactional do
  include ActiveSupport::Testing::TimeHelpers

  self.use_transactional_tests = false

  before do
    @deadline = 1.hour.from_now.change(usec: 0)
    @event = create(:event, :published, max_capacity: 4)
    @type = create(:ticket_type, :free, event: @event, quantity_available: 4)
    @actor = create(:user)
    organization = @event.organization
    create(:organization_membership, organization: organization, user: @actor, role: :manager)
    sponsor = organization.sponsors.create!(name: "Demo Sponsor")
    @package = organization.sponsor_packages.create!(name: "Demo Package", sponsor: sponsor, event: @event,
      claim_deadline_at: @deadline)
    @hold = @type.inventory_allocations.build
    InventoryAllocationManager.new(@hold).save!(name: "Sponsor block", quantity: 4, purpose: "sponsor",
      auto_release_at: 1.minute.ago)
    allow(described_class).to receive(:linking_enabled?).and_return(true)
  end

  def manager
    described_class.new(SponsorPackage.find(@package.id), actor: @actor)
  end

  def link_and_open!
    manager.link!(@hold)
    manager.open!
  end

  def assign(quantity)
    manager.assign!(@hold, guest_name: "Demo Guest", quantity: quantity)
  end

  def redeem(entry, quantity: nil)
    entry = GuestListEntry.find(entry.id)
    Commerce::OrderCreator.call(event: Event.find(@event.id),
      line_items: [{ ticket_type_id: @type.id, quantity: quantity || entry.quantity }],
      buyer_email: GuestListEntry::PLACEHOLDER_EMAIL, buyer_name: entry.guest_name,
      payment_required: false, service_fee: false, complimentary: true, source: "guest_list",
      guest_list_entry: entry, guest_list_actor: @actor).order
  rescue Commerce::OrderCreator::CheckoutError => error
    error
  end

  def while_locked(record, contender)
    pids = Queue.new
    worker = nil
    ApplicationRecord.transaction do
      record.lock!("FOR NO KEY UPDATE")
      observer = ApplicationRecord.connection
      owner_pid = observer.select_value("SELECT pg_backend_pid()")
      worker = Thread.new do
        Thread.current.report_on_exception = false
        ApplicationRecord.connection_pool.with_connection do |connection|
          pids << connection.select_value("SELECT pg_backend_pid()")
          contender.call
        end
      end
      worker_pid = Timeout.timeout(5) { pids.pop }
      expect(worker_pid).not_to eq(owner_pid)
      Timeout.timeout(5) do
        until observer.select_value("SELECT #{owner_pid} = ANY(pg_blocking_pids(#{worker_pid}))")
          raise "Contender returned before taking the #{record.class} lock: #{worker.value.inspect}" unless worker.alive?

          Thread.pass
        end
      end
      yield
    end
    Timeout.timeout(5) { worker.value }
  ensure
    worker&.join(5)
  end

  def expect_entry_locked(entry)
    expect do
      GuestListEntry.transaction(requires_new: true) { GuestListEntry.lock("FOR UPDATE NOWAIT").find(entry.id) }
    end.to raise_error(ActiveRecord::LockWaitTimeout)
  end

  it "redispatches a newly linked candidate only after leaving the generic lock scope" do
    redispatches = Queue.new
    allow(described_class).to receive(:release_due!).and_wrap_original do |original, *args, **options|
      redispatches << ApplicationRecord.connection.transaction_open?
      original.call(*args, **options)
    end
    while_locked(@event, -> { ReleaseInventoryAllocationsJob.perform_now }) { manager.link!(@hold) }
    expect(redispatches.pop(true)).to be(false)
    expect(redispatches).to be_empty
    expect(@hold.reload).to have_attributes(sponsor_package_id: @package.id, released_quantity: 0, auto_release_at: @deadline)
  end

  it "rereads a deadline extension after trying the linked sweep prefix" do
    link_and_open!
    travel_to(@deadline) do
      while_locked(@event, -> { ReleaseInventoryAllocationsJob.perform_now }) do
        manager.extend!(@deadline + 15.minutes)
      end
    end
    expect(@hold.reload).to have_attributes(auto_release_at: @deadline + 15.minutes, released_quantity: 0)
  end

  it "releases a cancelled reservation and a concurrent sweep completes only the remaining release" do
    link_and_open!
    entry = assign(3)
    observed = Queue.new
    allow_any_instance_of(Event).to receive(:notify_waitlist_if_available) do
      observed << ApplicationRecord.connection.transaction_open?
    end
    travel_to(@deadline) do
      while_locked(@event, -> { ReleaseInventoryAllocationsJob.perform_now }) do
        manager.cancel_assignment!(entry, @hold)
        expect(observed).to be_empty
      end
      expect(@hold.reload).to have_attributes(guest_quantity: 0, issued_quantity: 0, released_quantity: 4)
      expect([observed.pop(true), observed.pop(true)]).to eq([false, false])
      ReleaseInventoryAllocationsJob.perform_now
      expect(observed).to be_empty
    end
  end

  it "reduces an assignment on a fully assigned hold, never sweeps its reserved balance, and resells immediately" do
    link_and_open!
    entry = assign(4)
    travel_to(@deadline) do
      while_locked(@event, -> { described_class.release_due!(@hold.id, package_id: @package.id, due_at: @deadline) }) do
        manager.update_assignment!(entry, @hold, quantity: 2)
      end
      expect(@hold.reload).to have_attributes(guest_quantity: 2, released_quantity: 2, remaining_quantity: 0)
      expect(@type.reload.available_quantity).to eq(2)
      manager.update_assignment!(entry, @hold, quantity: 2)
      expect(@hold.reload.released_quantity).to eq(2)
      sale = Commerce::OrderCreator.call(event: @event, line_items: [{ ticket_type_id: @type.id, quantity: 2 }],
        buyer_name: "Demo Buyer", buyer_email: "buyer@example.invalid", enforce_buyer_limits: true).order
      expect(sale).to be_completed
      expect(redeem(entry)).to be_completed
      expect(@hold.reload).to have_attributes(issued_quantity: 2, released_quantity: 2, guest_quantity: 0, remaining_quantity: 0)
      expect(@type.reload).to have_attributes(quantity_sold: 4, available_quantity: 0)
    end
  end

  it "lets a queued public checkout buy a unit released while it waits for the event" do
    @event.update!(max_capacity: 5)
    @type.update!(quantity_available: 5)
    link_and_open!
    entry = assign(4)
    travel_to(@deadline) do
      checkout = lambda do
        Commerce::OrderCreator.call(event: Event.find(@event.id), line_items: [{ ticket_type_id: @type.id, quantity: 2 }],
          buyer_name: "Demo Buyer", buyer_email: "buyer@example.invalid", enforce_buyer_limits: true).order
      end
      expect(@type.reload.available_quantity).to eq(1)
      sale = while_locked(@event, checkout) { manager.update_assignment!(entry, @hold, quantity: 3) }
      expect(sale).to be_completed
      expect(sale.tickets.count).to eq(2)
      expect(@type.reload.available_quantity).to eq(0)
      expect(@hold.reload).to have_attributes(issued_quantity: 0, released_quantity: 1, guest_quantity: 3)
      expect(redeem(entry)).to be_completed
      expect(@type.reload.quantity_sold).to eq(5)
    end
  end

  it "retries the series prefix when a new selling event is linked while a report waits for the package" do
    series = @event.organization.event_series.create!(name: "Demo series")
    series.event_series_memberships.create!(event: @event, role: :regular_night, position: 0)
    @package.update!(event: nil, event_series: series)
    reported_events = while_locked(@package, -> { manager.read_stock { |lines, _| lines.map(&:event_id) } }) do
      manager.link!(@hold)
    end
    expect(reported_events).to eq([@event.id])
  end

  it "returns a pre-cutoff reduction to the package and refuses an oversized redemption" do
    link_and_open!
    entry = assign(3)
    manager.update_assignment!(entry, @hold, quantity: 2)
    expect(@hold.reload).to have_attributes(guest_quantity: 2, released_quantity: 0, remaining_quantity: 2)
    expect(@type.reload.available_quantity).to eq(0)
    expect(redeem(entry, quantity: 3)).to be_a(Commerce::OrderCreator::CheckoutError)
    expect(entry.reload).not_to be_redeemed
  end

  it "keeps reserved stock through a sweep racing late redemption" do
    link_and_open!
    entry = assign(2)
    travel_to(@deadline) do
      order = while_locked(@event, -> { redeem(entry) }) do
        ReleaseInventoryAllocationsJob.perform_now
      end
      expect(order).to be_completed
      expect(@hold.reload).to have_attributes(issued_quantity: 2, released_quantity: 2, guest_quantity: 0)
      ReleaseInventoryAllocationsJob.perform_now
      expect(@hold.reload.released_quantity).to eq(2)
      expect(@type.reload.available_quantity).to eq(2)
    end
  end

  it "locks the selling event before its included night and fulfills a late pass assignment" do
    InventoryAllocationManager.new(@hold).destroy!
    night = create(:event, :published, organizer_profile: @event.organizer_profile, max_capacity: 4)
    @type.ticket_type_included_events.create!(included_event: night, position: 0)
    @hold = @type.reload.inventory_allocations.build
    InventoryAllocationManager.new(@hold).save!(name: "Demo passes", quantity: 2, purpose: "sponsor")
    link_and_open!
    entry = assign(1)
    travel_to(@deadline) do
      ReleaseInventoryAllocationsJob.perform_now
      order = while_locked(night, -> { redeem(entry) }) do
        expect do
          Event.transaction(requires_new: true) { Event.lock("FOR NO KEY UPDATE NOWAIT").find(@event.id) }
        end.to raise_error(ActiveRecord::LockWaitTimeout)
      end
      expect(order).to be_completed
      expect(order.tickets.pluck(:event_id)).to contain_exactly(@event.id, night.id)
      expect(@hold.reload).to have_attributes(issued_quantity: 1, released_quantity: 1)
    end
  end

  it "rejects a stale cancellation once the guest has redeemed" do
    link_and_open!
    entry = assign(4)
    travel_to(@deadline) do
      contender = lambda do
        manager.cancel_assignment!(entry, @hold)
      rescue described_class::Invalid => error
        error
      end
      result = while_locked(@event, contender) do
        expect(redeem(entry)).to be_completed
      end
      expect(result).to be_a(described_class::Invalid)
      expect(@hold.reload).to have_attributes(issued_quantity: 4, released_quantity: 0)
    end
  end

  it "locks the guest before the inventory row for linked redemption and edit" do
    link_and_open!
    entry = assign(4)
    travel_to(@deadline) do
      while_locked(@hold, -> { manager.update_assignment!(GuestListEntry.find(entry.id), @hold, quantity: 3) }) do
        expect_entry_locked(entry)
      end
      expect(@hold.reload).to have_attributes(guest_quantity: 3, released_quantity: 1)
      result = while_locked(@hold, -> { redeem(entry) }) { expect_entry_locked(entry) }
      expect(result).to be_completed
      expect(@hold.reload).to have_attributes(issued_quantity: 3, released_quantity: 1)
    end
  end
end

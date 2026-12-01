# frozen_string_literal: true

require "rails_helper"
require "timeout"

RSpec.describe "Named inventory hold concurrency", :non_transactional do
  self.use_transactional_tests = false

  before do
    @event = create(:event, :published, max_capacity: 3)
    @type = create(:ticket_type, :free, event: @event, quantity_available: 3)
    @staff = create(:user)
    create(:organization_membership, organization: @event.organization, user: @staff, role: :box_office)
    create(:event_staff_assignment, event: @event, user: @staff, role: :box_office)
  end

  after do
    connection = ApplicationRecord.connection
    raise "Isolated test database required" unless connection.pool.db_config.database.end_with?("_test")

    connection.execute("TRUNCATE TABLE audit_logs, users, organizer_profiles, events, site_settings, checkout_attempts CASCADE")
  end

  def allocation(quantity, purpose: "sponsor", auto_release_at: nil)
    hold = @type.inventory_allocations.build
    InventoryAllocationManager.new(hold).save!(name: "Reserved group", purpose: purpose, quantity: quantity,
      auto_release_at: auto_release_at)
    hold
  end

  def online(quantity)
    Commerce::OrderCreator.call(event: Event.find(@event.id),
      line_items: [{ ticket_type_id: @type.id, quantity: quantity }],
      buyer_name: "Online Buyer", buyer_email: "online@example.invalid", enforce_buyer_limits: true).order
  rescue Commerce::OrderCreator::CheckoutError => error
    error
  end

  def while_locked(record, contender, &first)
    pids = Queue.new
    worker = nil
    ApplicationRecord.transaction do
      record.lock!("FOR NO KEY UPDATE")
      observer = ApplicationRecord.connection
      owner_pid = observer.select_value("SELECT pg_backend_pid()")
      worker = Thread.new do
        ApplicationRecord.connection_pool.with_connection do |connection|
          pids << connection.select_value("SELECT pg_backend_pid()")
          contender.call
        end
      end
      worker_pid = Timeout.timeout(3) { pids.pop }
      expect(worker_pid).not_to eq(owner_pid)
      Timeout.timeout(3) do
        loop do
          blocked = observer.select_value("SELECT #{owner_pid} = ANY(pg_blocking_pids(#{worker_pid}))")
          break if blocked
          raise "Contender returned before attempting the #{record.class} lock" unless worker.alive?

          Thread.pass
        end
      end
      first.call
    end
    Timeout.timeout(5) { worker.value }
  ensure
    worker&.join(5)
  end

  it "serializes a hold against online checkout for the same last tickets" do
    hold = nil
    result = while_locked(@event, -> { online(3) }) { hold = allocation(3) }
    expect(result).to be_a(Commerce::OrderCreator::CheckoutError)
    expect(hold.reload.remaining_quantity).to eq(3)
    expect(@type.reload.available_quantity).to eq(0)
    expect(@event.orders.count).to eq(0)
  end

  it "rechecks sellable inventory after a release commits" do
    hold = allocation(2)
    result = while_locked(@event, -> { online(3) }) { InventoryAllocationManager.new(hold).release! }
    expect(result).to be_completed
    expect(@type.reload.available_quantity).to eq(0)
    expect(hold.reload.released_quantity).to eq(2)
  end

  it "allows the box office to use its hold while online uses the last shared ticket" do
    hold = allocation(2, purpose: "box_office")
    result = while_locked(@event, -> { online(1) }) do
      sale = Commerce::CashSaleCreator.call(event: @event, user: @staff, idempotency_key: "hold-race",
        parameters: { sales_location: "Door", line_items: [{ ticket_type_id: @type.id, quantity: 2 }] })
      expect(sale.order).to be_completed
    end
    expect(result).to be_completed
    expect(hold.reload).to have_attributes(issued_quantity: 2, remaining_quantity: 0)
    expect(@type.reload).to have_attributes(quantity_sold: 3, available_quantity: 0)
  end

  it "locks the allocation row itself before a card checkout inserts its draw" do
    hold = allocation(2, purpose: "box_office")
    @type.update!(price_cents: 2_000)
    allow(LaunchCapabilities).to receive(:enabled?).and_call_original
    allow(LaunchCapabilities).to receive(:enabled?).with(:door_card).and_return(true)

    # Hold just the allocation row. This is compatible with the draw's FK
    # key-share lock, so removing OrderCreator's explicit lock fails this test.
    order = while_locked(hold, -> {
      Commerce::OrderCreator.call(event: Event.find(@event.id),
        line_items: [{ ticket_type_id: @type.id, quantity: 1 }], buyer_name: "Door Buyer",
        buyer_email: "door@example.invalid", payment_required: true, payment_provider: "clover",
        payment_method: "door_card", source: "box_office", sales_location: "Door").order
    }) do
      expect(hold.inventory_allocation_draws).to be_empty
    end
    expect(order).to be_pending
    expect(hold.inventory_allocation_draws.reload.sole.quantity).to eq(1)
  end

  it "makes the scheduled sweep and manual full release idempotent" do
    hold = allocation(3, auto_release_at: 1.minute.ago)
    while_locked(@event, -> { ReleaseInventoryAllocationsJob.perform_now }) do
      InventoryAllocationManager.new(hold).release!
    end
    expect(hold.reload).to have_attributes(released_quantity: 3, remaining_quantity: 0)
    expect(@type.reload.available_quantity).to eq(3)
    expect(AuditLog.where(action: "inventory_allocation.released", auditable: hold).count).to eq(1)
  end
end

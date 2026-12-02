# frozen_string_literal: true

require "rails_helper"
require "timeout"

RSpec.describe "Offline cash hold concurrency", :non_transactional do
  self.use_transactional_tests = false

  around do |example|
    previous = ENV["HAFAPASS_CHECKOUT_LOCK_TIMEOUT_MS"]
    ENV["HAFAPASS_CHECKOUT_LOCK_TIMEOUT_MS"] = "8000"
    example.run
  ensure
    ENV["HAFAPASS_CHECKOUT_LOCK_TIMEOUT_MS"] = previous
  end

  before do
    @event = create(:event, :published, starts_at: 1.hour.ago, ends_at: 4.hours.from_now, max_capacity: 2)
    @type = create(:ticket_type, event: @event, quantity_available: 2, price_cents: 1700)
    @seller = @event.organizer_profile.user
    @hold = @type.inventory_allocations.build
    InventoryAllocationManager.new(@hold).save!(name: "Door", purpose: "box_office", sales_location: "Door", quantity: 2)
    @items = [{ ticket_type_id: @type.id, quantity: 1 }]
    @pack = Commerce::OfflineCash::PackManager.issue!(event: @event, seller: @seller, device_id: SecureRandom.uuid,
      location: "Door", line_items: @items)
    @key = "box-office-#{SecureRandom.uuid}"
    @at = Time.current.iso8601(6)
  end

  after do
    connection = ApplicationRecord.connection
    raise "Isolated test database required" unless connection.pool.db_config.database.end_with?("_test")

    connection.execute("TRUNCATE TABLE audit_logs, users, organizer_profiles, events, site_settings, checkout_attempts CASCADE")
  end

  def sync
    Commerce::OfflineCash::SyncSale.call(pack: OfflineCashPack.find(@pack.id), key: @key,
      parameters: { device_id: @pack.device_id, line_items: @items, occurred_at: @at, tendered_cents: 2000, change_cents: 300 })
  end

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
      Timeout.timeout(3) do
        until db.select_value(ApplicationRecord.sanitize_sql_array(
            ["SELECT ? = ANY(pg_blocking_pids(?))", owner_pid, worker_pid]))
          raise "Contender did not wait for the first transaction" unless worker.alive?

          Thread.pass
        end
      end
      yield
    end
    Timeout.timeout(5) { worker.value }
  ensure
    worker&.join(5)
  end

  def lock_admit_prefix
    @seller.lock!("FOR NO KEY UPDATE")
    @event.organization.lock!("FOR NO KEY UPDATE")
    @event.lock!
  end

  it "serializes an online sale from the same hold without taking the offline ticket" do
    online = nil
    result = while_blocked(-> { lock_admit_prefix }, -> { sync }) do
      online = Commerce::CashSaleCreator.call(event: @event, user: @seller, idempotency_key: "online-hold-race",
        parameters: { line_items: @items, admit_now: true, sales_location: "Door" })
    end
    expect([online.order.tickets.sole, result.order.tickets.sole]).to all(have_attributes(inventory_allocation_id: @hold.id))
    expect(@hold.reload).to have_attributes(issued_quantity: 2, offline_reserved_quantity: 0)
    expect(@type.reload.quantity_sold).to eq(2)
  end

  it "records the sale and admission with a shortfall when manual release wins" do
    result = while_blocked(-> {
      @event.organization.lock!("FOR KEY SHARE")
      @event.lock!("FOR NO KEY UPDATE")
    }, -> { sync }) do
      InventoryAllocationManager.new(@hold).release!
    end
    expect(result.order.offline_cash_details.fetch("over_allotment_quantity")).to eq(1)
    expect(result.order.tickets.sole).to have_attributes(status: "checked_in", inventory_allocation_id: nil)
    expect(@hold.reload).to have_attributes(released_quantity: 2, issued_quantity: 0, offline_reserved_quantity: 0)
    expect(Commerce::DrawerReport.call(event: @event).fetch(:offline_over_allotment_orders)).to eq(1)
  end

  it "replays a simultaneous sync without a second order, draw or admission" do
    first = nil
    second = while_blocked(-> { lock_admit_prefix }, -> { sync }) { first = sync }
    expect(second).to have_attributes(order: first.order, replayed: true)
    expect(@event.orders.count).to eq(1)
    expect(AdmissionAction.where(event: @event).count).to eq(1)
    expect(@hold.reload).to have_attributes(issued_quantity: 1, offline_reserved_quantity: 0)
  end
end

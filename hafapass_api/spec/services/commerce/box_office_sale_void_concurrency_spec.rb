# frozen_string_literal: true

require "rails_helper"
require "timeout"

# Two connections race "Undo last sale" against the seller's next cash sale and
# against a scanner sync of the voided ticket. Every path takes actor →
# organization → event first (docs/LOCKING.md), so they serialize without
# deadlock and the loser sees the winner's committed state.
RSpec.describe Commerce::BoxOfficeSaleVoid, "concurrency", type: :request do
  self.use_transactional_tests = false

  around do |example|
    previous = ENV["HAFAPASS_CHECKOUT_LOCK_TIMEOUT_MS"]
    ENV["HAFAPASS_CHECKOUT_LOCK_TIMEOUT_MS"] = "8000"
    example.run
  ensure
    ENV["HAFAPASS_CHECKOUT_LOCK_TIMEOUT_MS"] = previous
  end

  before do
    raise "Concurrency tests require PostgreSQL test" unless Rails.env.test? &&
      ActiveRecord::Base.connection.adapter_name == "PostgreSQL"

    clean_data
    ScanAccessTrackingTestHelper.initialize_cutoff!
    allow(EmailService).to receive(:send_order_confirmation_async)
    allow(EmailService).to receive(:send_refund_notification_async)
    allow(Stripe::StripeClient).to receive(:new).and_raise("NO PROVIDER CLIENTS ALLOWED")

    @event = create(:event, :published, starts_at: 1.hour.ago, ends_at: 4.hours.from_now, re_entry_mode: "exit_scan")
    @organization = @event.organization
    @ticket_type = create(:ticket_type, event: @event, price_cents: 1700, quantity_available: 100)

    @seller = create(:user)
    create(:organization_membership, organization: @organization, user: @seller, role: :box_office)
    create(:event_staff_assignment, event: @event, user: @seller, role: :box_office)

    @scanner_staff = create(:user)
    create(:organization_membership, organization: @organization, user: @scanner_staff, role: :scanner)
    create(:event_staff_assignment, event: @event, user: @scanner_staff, role: :scanner)
  end

  after { clean_data }

  def clean_data
    raise "Isolated test database required" unless Rails.env.test? &&
      ActiveRecord::Base.connection_db_config.database.end_with?("_test")

    ActiveRecord::Base.connection_pool.with_connection do |connection|
      tables = connection.tables - %w[schema_migrations ar_internal_metadata]
      connection.execute("TRUNCATE #{tables.map { |t| connection.quote_table_name(t) }.join(', ')} RESTART IDENTITY CASCADE")
    end
  end

  def sell(quantity: 2)
    Commerce::CashSaleCreator.call(
      event: Event.find(@event.id),
      user: User.find(@seller.id),
      parameters: {
        line_items: [{ ticket_type_id: @ticket_type.id, quantity: quantity }],
        payment_method: "door_cash",
        admit_now: true,
        sales_location: "Door"
      },
      idempotency_key: "void-race-#{SecureRandom.hex(4)}"
    )
  end

  def void(order)
    described_class.call(event: Event.find(@event.id), user: User.find(@seller.id), order_id: order.id)
  end

  def scan(device, manifest, ticket)
    Admissions::Reconciler.call(
      device: ScannerDevice.find(device.id),
      actor: User.find(@scanner_staff.id),
      actions: [{
        action_uuid: SecureRandom.uuid,
        sequence: 1,
        kind: "admit",
        source: "online",
        ticket_id: ticket.id,
        credential_hash: Digest::SHA256.hexdigest(ticket.scan_credential),
        manifest_version: manifest.version,
        occurred_at: Time.current.iso8601
      }]
    )
  end

  def blocked_by?(waiting_pid, holding_pid)
    ActiveRecord::Base.connection_pool.with_connection do |connection|
      blockers = connection.select_value("SELECT pg_blocking_pids(#{waiting_pid.to_i})::text")
      blockers.to_s.scan(/\d+/).map(&:to_i).include?(holding_pid.to_i)
    end
  end

  def await(seconds: 8)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
    until yield
      raise "Timed out waiting for expected PostgreSQL lock contention" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

      sleep 0.02
    end
  end

  def spawn_worker(name, outcomes, pids)
    Thread.new do
      Thread.current[:race_worker] = name
      ActiveRecord::Base.connection_pool.with_connection(prevent_permanent_checkout: true) do |connection|
        connection.execute("SET lock_timeout = '8s'")
        pids << [name, connection.select_value("SELECT pg_backend_pid()").to_i]
        outcomes << [name, yield]
      ensure
        connection.execute("RESET lock_timeout")
      end
    rescue StandardError => error
      outcomes << [name, error]
    ensure
      ActiveRecord::Base.connection_pool.release_connection
    end
  end

  # Runs `first` until it is about to write `pause_action`'s audit row (all of
  # its locks held), starts `second`, proves `second` waits on `first`, then
  # lets both finish. Returns { first_name => result, second_name => result }.
  def race(first:, second:, pause_action:)
    paused = Queue.new
    release = Queue.new
    outcomes = Queue.new
    pids = Queue.new
    first_name, first_work = first
    second_name, second_work = second

    allow(AuditLogger).to receive(:write!).and_wrap_original do |original, **args|
      if Thread.current[:race_worker] == first_name && args[:action] == pause_action && !Thread.current[:paused]
        Thread.current[:paused] = true
        paused << true
        Timeout.timeout(8) { release.pop }
      end
      original.call(**args)
    end

    t_first = spawn_worker(first_name, outcomes, pids, &first_work)
    first_pid = Timeout.timeout(8) { pids.pop }.last
    Timeout.timeout(8) { paused.pop }

    t_second = spawn_worker(second_name, outcomes, pids, &second_work)
    second_pid = Timeout.timeout(8) { pids.pop }.last
    expect(second_pid).not_to eq(first_pid)
    await { blocked_by?(second_pid, first_pid) }

    release << true
    Timeout.timeout(12) { [t_first, t_second].each(&:join) }
    2.times.map { outcomes.pop }.to_h
  ensure
    release << true if release
    Timeout.timeout(12) { [t_first, t_second].compact.each(&:join) }
  end

  def expect_no_deadlock(results)
    expect(results.values.grep(ActiveRecord::Deadlocked)).to be_empty, results.inspect
    expect(results.values.grep(ActiveRecord::LockWaitTimeout)).to be_empty, results.inspect
  end

  it "voids first while the seller's next sale waits, then the next sale completes" do
    order = sell.order

    results = race(
      first: [:void, -> { void(order) }],
      second: [:next_sale, -> { sell(quantity: 1) }],
      pause_action: "box_office.cash_sale_voided"
    )
    expect_no_deadlock(results)
    expect(results.values.grep(Exception)).to be_empty, results.inspect

    expect(results.fetch(:void).order.reload).to be_refunded
    expect(order.tickets.reload).to all(be_cancelled)
    next_order = results.fetch(:next_sale).order
    expect(next_order).to be_completed
    expect(next_order.tickets.reload).to all(be_checked_in)
    expect(@ticket_type.reload.quantity_sold).to eq(1)
    expect(Admissions::Counts.call(event: @event.reload)).to include(admitted: 1)
  end

  it "lets the next sale win when it commits first, and then refuses the stale undo" do
    order = sell.order

    results = race(
      first: [:next_sale, -> { sell(quantity: 1) }],
      second: [:void, -> { void(order) }],
      pause_action: "box_office.cash_sale_created"
    )
    expect_no_deadlock(results)
    expect(results.fetch(:next_sale)).to be_a(Commerce::CashSaleCreator::Result)
    expect(results.fetch(:void)).to be_a(described_class::Refused)
    expect(results.fetch(:void).message).to match(/most recent/)
    expect(order.reload).to be_completed
    expect(order.refunds).to be_empty
    expect(@ticket_type.reload.quantity_sold).to eq(3)
  end

  it "voids first while a scan of the same ticket waits; the scan then sees a revoked ticket" do
    order = sell(quantity: 1).order
    ticket = order.tickets.sole
    device = Admissions::DeviceRegistrar.call(event: @event, user: @scanner_staff, identifier: "gate-1", name: "Gate")
    manifest = Admissions::ManifestBuilder.call(event: @event, actor: @scanner_staff)

    results = race(
      first: [:void, -> { void(order) }],
      second: [:scan, -> { scan(device, manifest, ticket) }],
      pause_action: "box_office.cash_sale_voided"
    )
    expect_no_deadlock(results)
    expect(results.values.grep(Exception)).to be_empty, results.inspect
    expect(ticket.reload).to be_cancelled
    expect(results.fetch(:scan).sole.action).not_to be_result_accepted
    expect(Admissions::Counts.call(event: @event.reload)).to include(admitted: 0, currently_inside: 0)
  end

  it "refuses the undo when the seller's assignment is removed while it waits for the locks" do
    order = sell(quantity: 1).order
    locked = Queue.new
    release = Queue.new
    outcomes = Queue.new
    pids = Queue.new

    # A manager's team change holds the organization, as EventStaffAssignmentsController does.
    holder = spawn_worker(:team_change, outcomes, pids) do
      Order.transaction do
        Organization.find(@organization.id).lock!("FOR NO KEY UPDATE")
        locked << true
        Timeout.timeout(8) { release.pop }
        EventStaffAssignment.find_by!(event_id: @event.id, user_id: @seller.id).update!(status: :revoked)
      end
      :revoked
    end
    holder_pid = Timeout.timeout(8) { pids.pop }.last
    Timeout.timeout(8) { locked.pop }

    worker = spawn_worker(:void, outcomes, pids) do
      # The request passed its permission check before the change committed.
      raise "seller should still have access" unless OrganizationAuthorization.allowed?(user: User.find(@seller.id),
        organization: Organization.find(@organization.id), permission: :box_office, event: Event.find(@event.id))

      void(order)
    end
    void_pid = Timeout.timeout(8) { pids.pop }.last
    await { blocked_by?(void_pid, holder_pid) }
    release << true
    Timeout.timeout(12) { [holder, worker].each(&:join) }

    results = 2.times.map { outcomes.pop }.to_h
    expect(results.fetch(:team_change)).to eq(:revoked)
    expect(results.fetch(:void)).to be_a(described_class::Refused)
    expect(results.fetch(:void).message).to match(/access for this event has ended/)
    expect(order.reload).to be_completed
    expect(order.refunds).to be_empty
    expect(order.tickets).to all(be_checked_in)
  ensure
    release << true if release
    Timeout.timeout(12) { [holder, worker].compact.each(&:join) }
  end

  it "lets a scan win when it commits first, and then refuses the undo" do
    order = sell(quantity: 1).order
    ticket = order.tickets.sole
    device = Admissions::DeviceRegistrar.call(event: @event, user: @scanner_staff, identifier: "gate-1", name: "Gate")
    manifest = Admissions::ManifestBuilder.call(event: @event, actor: @scanner_staff)

    results = race(
      first: [:scan, -> { scan(device, manifest, ticket) }],
      second: [:void, -> { void(order) }],
      pause_action: "ticket.admission_reconciled"
    )
    expect_no_deadlock(results)
    expect(results.fetch(:scan)).to be_an(Array)
    expect(results.fetch(:void)).to be_a(described_class::Refused)
    expect(results.fetch(:void).message).to match(/scanned since/)
    expect(ticket.reload).to be_checked_in
    expect(order.reload.refunds).to be_empty
  end
end

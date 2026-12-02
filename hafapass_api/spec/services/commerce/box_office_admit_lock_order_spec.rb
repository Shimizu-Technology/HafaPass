# frozen_string_literal: true

require "rails_helper"
require "timeout"

RSpec.describe "Box office sell-and-admit lock ordering", type: :request, webmock: true do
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

    @existing_order = create(:order, event: @event)
    @existing_ticket = create(:ticket, event: @event, order: @existing_order, ticket_type: @ticket_type)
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

  def prepare_device_and_manifest(user)
    device = Admissions::DeviceRegistrar.call(event: @event, user: user, identifier: "gate-#{user.id}", name: "North Gate")
    manifest = Admissions::ManifestBuilder.call(event: @event, actor: user)
    [device, manifest]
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

  [
    ["same actor (seller also runs scanner sync)", -> { @seller }],
    ["different actors (door scanner vs box office seller)", -> { @scanner_staff }]
  ].each do |label, scanner_user_proc|
    it "completes sell-and-admit concurrently with scanner sync without deadlock (#{label})" do
      scanner_user = instance_exec(&scanner_user_proc)
      device, manifest = prepare_device_and_manifest(scanner_user)

      paused = Queue.new
      release = Queue.new
      outcomes = Queue.new
      pids = Queue.new

      # Hold sell-and-admit right before writing its ticket.checked_in audit
      # (while holding actor + org + event + order + tickets + inventory locks)
      # so the concurrent scanner sync actually blocks on the shared prefix.
      allow(AuditLogger).to receive(:write!).and_wrap_original do |original, **args|
        if Thread.current[:race_worker] == :box_office && args[:action] == "ticket.checked_in" && !Thread.current[:paused]
          Thread.current[:paused] = true
          paused << true
          Timeout.timeout(8) { release.pop }
        end
        original.call(**args)
      end

      t_box = spawn_worker(:box_office, outcomes, pids) do
        Commerce::CashSaleCreator.call(
          event: Event.find(@event.id),
          user: User.find(@seller.id),
          parameters: {
            line_items: [{ ticket_type_id: @ticket_type.id, quantity: 2 }],
            payment_method: "door_cash",
            admit_now: true,
            sales_location: "Door"
          },
          idempotency_key: "race-admit-#{SecureRandom.hex(4)}"
        )
      end

      box_pid = Timeout.timeout(8) { pids.pop }.last
      Timeout.timeout(8) { paused.pop }

      t_sync = spawn_worker(:scanner_sync, outcomes, pids) do
        Admissions::Reconciler.call(
          device: ScannerDevice.find(device.id),
          actor: User.find(scanner_user.id),
          actions: [{
            action_uuid: SecureRandom.uuid,
            sequence: 1,
            kind: "admit",
            source: "online",
            ticket_id: @existing_ticket.id,
            credential_hash: Digest::SHA256.hexdigest(@existing_ticket.scan_credential),
            manifest_version: manifest.version,
            occurred_at: (manifest.generated_at + 1.second).iso8601
          }]
        )
      end

      sync_pid = Timeout.timeout(8) { pids.pop }.last
      expect(sync_pid).not_to eq(box_pid)
      await { blocked_by?(sync_pid, box_pid) }

      release << true
      Timeout.timeout(12) { [t_box, t_sync].each(&:join) }

      results = 2.times.map { outcomes.pop }.to_h
      expect(results.values.grep(Exception)).to be_empty,
        results.transform_values { |v| v.is_a?(Exception) ? "#{v.class}: #{v.message}" : v.class.name }.inspect

      cash_result = results.fetch(:box_office)
      expect(cash_result.order).to be_completed
      expect(cash_result.order.tickets.reload).to all(be_checked_in)

      sync_result = results.fetch(:scanner_sync).sole
      expect(sync_result.action).to be_result_accepted
      expect(@existing_ticket.reload).to be_checked_in

      counts = Admissions::Counts.call(event: @event.reload)
      expect(counts[:admitted]).to eq(3)
      expect(counts[:currently_inside]).to eq(3)
      expect(counts[:live_headcount]).to eq(3)
    ensure
      release << true if release
      Timeout.timeout(12) { [t_box, t_sync].compact.each(&:join) }
    end
  end

  it "does not deadlock against an event-first lifecycle holding the event and taking an organization audit FK" do
    race = race_against_event_audit(event: @event, organization: @organization) do
      Commerce::CashSaleCreator.call(
        event: Event.find(@event.id),
        user: User.find(@seller.id),
        parameters: {
          line_items: [{ ticket_type_id: @ticket_type.id, quantity: 1 }],
          payment_method: "door_cash",
          admit_now: true,
          sales_location: "Door"
        },
        idempotency_key: "race-event-audit-#{SecureRandom.hex(4)}"
      )
    end

    expect(race[:holder]).to eq(:committed)
    expect(race[:worker]).to be_a(Commerce::CashSaleCreator::Result)
    expect(race[:worker].order.tickets.sole).to be_checked_in
  end

  it "waits for an included night's inventory lifecycle when the night has a lower ID than the selling event" do
    night = @event
    pass_event = create(:event, :published, organizer_profile: night.organizer_profile, organization: @organization,
      starts_at: 1.hour.ago, ends_at: 4.hours.from_now)
    create(:event_staff_assignment, event: pass_event, user: @seller, role: :box_office)
    pass = create(:ticket_type, event: pass_event, is_pass: true, quantity_available: 10)
    pass.ticket_type_included_events.create!(included_event: night)

    race = race_against_event_audit(event: night, organization: @organization) do
      Commerce::CashSaleCreator.call(event: Event.find(pass_event.id), user: User.find(@seller.id),
        parameters: { line_items: [{ ticket_type_id: pass.id, quantity: 1 }], admit_now: true, sales_location: "Door" },
        idempotency_key: "race-pass-admit-#{SecureRandom.hex(4)}")
    end

    expect(race[:holder]).to eq(:committed)
    expect(race[:worker]).to be_a(Commerce::CashSaleCreator::Result)
    expect(race[:worker].order.tickets.find_by!(event: night)).to be_checked_in
    expect(race[:worker].order.tickets.find_by!(event: pass_event)).to be_issued
  end

  it "completes cleanly in the reverse interleaving (scanner sync acquires prefix first, sell-and-admit waits)" do
    device, manifest = prepare_device_and_manifest(@seller)

    paused = Queue.new
    release = Queue.new
    outcomes = Queue.new
    pids = Queue.new

    allow(AuditLogger).to receive(:write!).and_wrap_original do |original, **args|
      if Thread.current[:race_worker] == :scanner_sync && !Thread.current[:paused]
        Thread.current[:paused] = true
        paused << true
        Timeout.timeout(8) { release.pop }
      end
      original.call(**args)
    end

    t_sync = spawn_worker(:scanner_sync, outcomes, pids) do
      Admissions::Reconciler.call(
        device: ScannerDevice.find(device.id),
        actor: User.find(@seller.id),
        actions: [{
          action_uuid: SecureRandom.uuid,
          sequence: 1,
          kind: "admit",
          source: "online",
          ticket_id: @existing_ticket.id,
          credential_hash: Digest::SHA256.hexdigest(@existing_ticket.scan_credential),
          manifest_version: manifest.version,
          occurred_at: (manifest.generated_at + 1.second).iso8601
        }]
      )
    end

    sync_pid = Timeout.timeout(8) { pids.pop }.last
    Timeout.timeout(8) { paused.pop }

    t_box = spawn_worker(:box_office, outcomes, pids) do
      Commerce::CashSaleCreator.call(
        event: Event.find(@event.id),
        user: User.find(@seller.id),
        parameters: {
          line_items: [{ ticket_type_id: @ticket_type.id, quantity: 1 }],
          payment_method: "door_cash",
          admit_now: true,
          sales_location: "Door"
        },
        idempotency_key: "race-reverse-#{SecureRandom.hex(4)}"
      )
    end

    box_pid = Timeout.timeout(8) { pids.pop }.last
    expect(box_pid).not_to eq(sync_pid)
    await { blocked_by?(box_pid, sync_pid) }

    release << true
    Timeout.timeout(12) { [t_sync, t_box].each(&:join) }

    results = 2.times.map { outcomes.pop }.to_h
    expect(results.values.grep(Exception)).to be_empty,
      results.transform_values { |v| v.is_a?(Exception) ? "#{v.class}: #{v.message}" : v.class.name }.inspect
    expect(results.fetch(:box_office).order.tickets.sole).to be_checked_in
    expect(results.fetch(:scanner_sync).sole.action).to be_result_accepted
  ensure
    release << true if release
    Timeout.timeout(12) { [t_sync, t_box].compact.each(&:join) }
  end

  it "negative control: fails with PostgreSQL Deadlocked against real scanner sync when cash sale acquires actor/org late" do
    device, manifest = prepare_device_and_manifest(@seller)

    sync_has_actor_and_org = Queue.new
    let_sync_lock_event = Queue.new
    broken_has_event = Queue.new
    run_late_checkin = Queue.new
    outcomes = Queue.new
    pids = Queue.new

    # Pause real Admissions::Reconciler right after it has acquired actor + org
    # (FOR NO KEY UPDATE) and right before it requests event.lock! (FOR UPDATE).
    allow_any_instance_of(Event).to receive(:lock!).and_wrap_original do |original, *args|
      if Thread.current[:race_worker] == :scanner_sync && !Thread.current[:paused_event_lock]
        Thread.current[:paused_event_lock] = true
        sync_has_actor_and_org << true
        Timeout.timeout(8) { let_sync_lock_event.pop }
      end
      original.call(*args)
    end

    t_sync = spawn_worker(:scanner_sync, outcomes, pids) do
      Admissions::Reconciler.call(
        device: ScannerDevice.find(device.id),
        actor: User.find(@seller.id),
        actions: [{
          action_uuid: SecureRandom.uuid,
          sequence: 1,
          kind: "admit",
          source: "online",
          ticket_id: @existing_ticket.id,
          credential_hash: Digest::SHA256.hexdigest(@existing_ticket.scan_credential),
          manifest_version: manifest.version,
          occurred_at: (manifest.generated_at + 1.second).iso8601
        }]
      )
    end

    sync_pid = Timeout.timeout(8) { pids.pop }.last
    Timeout.timeout(8) { sync_has_actor_and_org.pop }

    # Broken sell-and-admit: takes plain cash locks (org FOR KEY SHARE -> event FOR NO KEY UPDATE)
    # and then performs a deliberately late Ticket#check_in!(actor:) inside the same transaction.
    t_broken = spawn_worker(:broken_admit, outcomes, pids) do
      Order.transaction do
        Organization.find(@organization.id).lock!("FOR KEY SHARE")
        Event.find(@event.id).lock!("FOR NO KEY UPDATE")
        broken_has_event << true
        Timeout.timeout(8) { run_late_checkin.pop }
        Ticket.find(@existing_ticket.id).check_in!(actor: User.find(@seller.id))
      end
      :ok
    end

    broken_pid = Timeout.timeout(8) { pids.pop }.last
    Timeout.timeout(8) { broken_has_event.pop }

    # Let Reconciler attempt event.lock! -> blocks on broken_admit's event lock.
    let_sync_lock_event << true
    await { blocked_by?(sync_pid, broken_pid) }

    # Now let broken_admit perform its late actor/org lock -> PostgreSQL deadlocks.
    run_late_checkin << true
    Timeout.timeout(12) { [t_sync, t_broken].each(&:join) }

    results = 2.times.map { outcomes.pop }.to_h
    expect(results.values.any? { |v| v.is_a?(ActiveRecord::Deadlocked) }).to be(true),
      "Expected PostgreSQL deadlock on deliberately late actor/org acquisition, got #{results.inspect}"
  ensure
    let_sync_lock_event << true if let_sync_lock_event
    run_late_checkin << true if run_late_checkin
    Timeout.timeout(12) { [t_sync, t_broken].compact.each(&:join) }
  end

  it "reconciles an offline scanner sync for the same sell-and-admit ticket as a conflict without double-counting" do
    cash_result = Commerce::CashSaleCreator.call(
      event: @event,
      user: @seller,
      parameters: {
        line_items: [{ ticket_type_id: @ticket_type.id, quantity: 1 }],
        payment_method: "door_cash",
        admit_now: true,
        sales_location: "Door"
      },
      idempotency_key: "offline-same-ticket-#{SecureRandom.hex(4)}"
    )
    admitted_ticket = cash_result.order.tickets.sole
    expect(admitted_ticket).to be_checked_in

    device, manifest = prepare_device_and_manifest(@scanner_staff)

    reconciled = Admissions::Reconciler.call(
      device: device,
      actor: @scanner_staff,
      actions: [{
        action_uuid: SecureRandom.uuid,
        sequence: 1,
        kind: "admit",
        source: "offline",
        ticket_id: admitted_ticket.id,
        credential_hash: Digest::SHA256.hexdigest(admitted_ticket.scan_credential),
        manifest_version: manifest.version,
        occurred_at: (manifest.generated_at + 5.seconds).iso8601
      }]
    )

    action = reconciled.sole.action
    expect(action).to have_attributes(source: "offline", result: "conflict", reason_code: "already_inside")

    counts = Admissions::Counts.call(event: @event.reload)
    expect(counts).to include(admitted: 1, currently_inside: 1, live_headcount: 1, conflicts: 1)
  end

  it "bounds sell-and-admit parent lock waits with CheckoutLock.with_timeout" do
    ENV["HAFAPASS_CHECKOUT_LOCK_TIMEOUT_MS"] = "150"
    locked = Queue.new
    release = Queue.new
    outcomes = Queue.new
    pids = Queue.new

    holder = spawn_worker(:holder, outcomes, pids) do
      Order.transaction do
        Organization.find(@organization.id).lock!("FOR NO KEY UPDATE")
        locked << true
        Timeout.timeout(8) { release.pop }
      end
      :held
    end

    Timeout.timeout(8) { pids.pop }
    Timeout.timeout(8) { locked.pop }

    expect {
      Commerce::CashSaleCreator.call(
        event: Event.find(@event.id),
        user: User.find(@seller.id),
        parameters: {
          line_items: [{ ticket_type_id: @ticket_type.id, quantity: 1 }],
          payment_method: "door_cash",
          admit_now: true,
          sales_location: "Door"
        },
        idempotency_key: "timeout-admit-#{SecureRandom.hex(4)}"
      )
    }.to raise_error(Commerce::CheckoutLock::Busy)

  ensure
    release << true if release
    Timeout.timeout(12) { holder&.join }
  end
end

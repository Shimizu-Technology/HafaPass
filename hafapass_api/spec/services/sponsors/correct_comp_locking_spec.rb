# frozen_string_literal: true

require "rails_helper"
require "timeout"

RSpec.describe "Sponsor comp correction locking (p1.17c)" do
  self.use_transactional_tests = false

  before do
    raise "Concurrency tests require PostgreSQL test" unless Rails.env.test? &&
      ActiveRecord::Base.connection.adapter_name == "PostgreSQL"

    clean_data
    allow(Sponsors::PackageManager).to receive(:linking_enabled?).and_return(true)

    @profile = create(:organizer_profile, :verified)
    @event = create(:event, :published, organizer_profile: @profile, organization: @profile.organization,
      starts_at: 1.hour.ago, ends_at: 5.hours.from_now, max_capacity: 20, timezone: "Pacific/Guam")
    @organization = @event.organization
    @type = create(:ticket_type, event: @event, name: "Courtside", price_cents: 4000, quantity_available: 20)
    @actor = create(:user)
    create(:organization_membership, organization: @organization, user: @actor, role: :manager)
    @package = @organization.sponsor_packages.create!(name: "Courtside package",
      sponsor: @organization.sponsors.create!(name: "Sponsor"), event: @event,
      claim_deadline_at: 2.days.from_now.change(usec: 0))
    allocation = @type.inventory_allocations.build
    InventoryAllocationManager.new(allocation).save!(name: "Sponsor block", purpose: "sponsor", quantity: 4)
    @hold = allocation
    Sponsors::PackageManager.new(@package, actor: @actor).link!(@hold)
    Sponsors::PackageManager.new(@package.reload, actor: @actor).open!
  end

  around do |example|
    keys = %w[HAFAPASS_ENCRYPTED_DELIVERY_WRITES HAFAPASS_ENFORCE_AGE_ACKNOWLEDGEMENT]
    original = ENV.to_h.slice(*keys)
    keys.each { |key| ENV.delete(key) }
    example.run
  ensure
    keys.each { |key| original.key?(key) ? ENV[key] = original[key] : ENV.delete(key) }
  end

  after { clean_data }

  def clean_data
    raise "Isolated test database required" unless Rails.env.test? &&
      ActiveRecord::Base.connection_db_config.database.end_with?("_test")

    ActiveRecord::Base.connection_pool.with_connection do |connection|
      tables = connection.tables - %w[schema_migrations ar_internal_metadata]
      next if tables.empty?
      connection.transaction do
        connection.execute("SET LOCAL hafapass.audit_truncate = 'on'")
        connection.execute("TRUNCATE #{tables.map { |t| connection.quote_table_name(t) }.join(', ')} RESTART IDENTITY CASCADE")
      end
    end
  end

  def issue_comps!(count)
    recipients = count.times.map { |i| {
      name: "Guest #{i + 1}", email: "guest#{i + 1}@example.test",
      lines: [{ allocation_id: @hold.id, quantity: 1 }]
    } }
    Sponsors::CompIssuer.call(package: @package.reload, actor: @actor,
      idempotency_key: "issue-#{count}-#{SecureRandom.hex(4)}", recipients: recipients).orders
  end

  def blocked_by?(waiting_pid, holding_pid)
    ActiveRecord::Base.connection_pool.with_connection(prevent_permanent_checkout: true) do |connection|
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
        pids << [name, connection.select_value("SELECT pg_backend_pid()").to_i]
        outcomes << [name, yield]
      end
    rescue StandardError => error
      outcomes << [name, error]
    ensure
      ActiveRecord::Base.connection_pool.release_connection
    end
  end

  it "serializes correction against a concurrent release with pg_blocking_pids verification" do
    orders = issue_comps!(2)
    root = orders.first.tickets.where(parent_ticket_id: nil).sole

    paused = Queue.new
    release = Queue.new
    outcomes = Queue.new
    pids = Queue.new

    allow(AuditLogger).to receive(:write!).and_wrap_original do |original, **args|
      if Thread.current[:race_worker] == :corrected && args[:action] == "sponsor_package.comp_corrected" && !Thread.current[:paused]
        Thread.current[:paused] = true
        paused << true
        Timeout.timeout(10) { release.pop }
      end
      original.call(**args)
    end

    t_correct = spawn_worker(:corrected, outcomes, pids) do
      Sponsors::CorrectComp.call(
        package: SponsorPackage.find(@package.id), ticket: Ticket.find(root.id), actor: User.find(@actor.id),
        idempotency_key: "race-correct-#{SecureRandom.hex(4)}",
        recipient: { name: "Replace", email: "replace@example.test" }
      )
    end
    correct_pid = Timeout.timeout(8) { pids.pop }.last
    Timeout.timeout(8) { paused.pop }

    t_release = spawn_worker(:released, outcomes, pids) do
      Sponsors::PackageManager.new(SponsorPackage.find(@package.id), actor: User.find(@actor.id))
        .release!(InventoryAllocation.find(@hold.id), quantity: 1)
    end
    release_pid = Timeout.timeout(8) { pids.pop }.last
    expect(release_pid).not_to eq(correct_pid)
    await { blocked_by?(release_pid, correct_pid) }

    release << true
    Timeout.timeout(12) { [t_correct, t_release].each(&:join) }
    results = 2.times.map { outcomes.pop }.to_h

    expect(results.values.grep(ActiveRecord::Deadlocked)).to be_empty, results.inspect
    expect(results.values.grep(ActiveRecord::LockWaitTimeout)).to be_empty, results.inspect
    expect(results.values.grep(Exception)).to be_empty, "Unexpected errors: #{results.inspect}"

    @hold.reload
    expect(@hold.corrected_quantity).to eq(1)
    expect(SponsorCompCorrection.count).to eq(1)
    expect(@hold.released_quantity).to be >= 1
    expect(@hold.remaining_quantity).to be >= 0
  ensure
    release << true if release
    Timeout.timeout(12) { [t_correct, t_release].compact.each(&:join) }
  end

  it "serializes correction against a concurrent admit so only one succeeds cleanly" do
    orders = issue_comps!(1)
    root = orders.sole.tickets.where(parent_ticket_id: nil).sole
    scanner = create(:user)
    create(:organization_membership, organization: @organization, user: scanner, role: :scanner)
    create(:event_staff_assignment, event: @event, user: scanner, role: :scanner)
    device = Admissions::DeviceRegistrar.call(event: @event, user: scanner, identifier: "g1", name: "Gate")
    manifest = Admissions::ManifestBuilder.call(event: @event, actor: scanner)

    paused = Queue.new
    release = Queue.new
    outcomes = Queue.new
    pids = Queue.new

    allow(AuditLogger).to receive(:write!).and_wrap_original do |original, **args|
      if Thread.current[:race_worker] == :corrected && args[:action] == "sponsor_package.comp_corrected" && !Thread.current[:paused]
        Thread.current[:paused] = true
        paused << true
        Timeout.timeout(10) { release.pop }
      end
      original.call(**args)
    end

    t_correct = spawn_worker(:corrected, outcomes, pids) do
      Sponsors::CorrectComp.call(
        package: SponsorPackage.find(@package.id), ticket: Ticket.find(root.id), actor: User.find(@actor.id),
        idempotency_key: "race-admit-#{SecureRandom.hex(4)}",
        recipient: { name: "Replace", email: "replace@example.test" }
      )
    end
    correct_pid = Timeout.timeout(8) { pids.pop }.last
    Timeout.timeout(8) { paused.pop }

    t_admit = spawn_worker(:admitted, outcomes, pids) do
      Admissions::Reconciler.call(
        device: ScannerDevice.find(device.id), actor: User.find(scanner.id),
        actions: [{
          action_uuid: SecureRandom.uuid, sequence: 1, kind: "admit", source: "online",
          ticket_id: root.id, credential_hash: Digest::SHA256.hexdigest(root.scan_credential),
          manifest_version: manifest.version, occurred_at: Time.current.iso8601
        }]
      )
    end
    admit_pid = Timeout.timeout(8) { pids.pop }.last
    expect(admit_pid).not_to eq(correct_pid)
    await { blocked_by?(admit_pid, correct_pid) }

    release << true
    Timeout.timeout(12) { [t_correct, t_admit].each(&:join) }
    results = 2.times.map { outcomes.pop }.to_h

    expect(results.values.grep(ActiveRecord::Deadlocked)).to be_empty, results.inspect
    expect(results.values.grep(ActiveRecord::LockWaitTimeout)).to be_empty, results.inspect

    admitted_result = results[:admitted]
    expect(admitted_result).not_to be_a(Exception), "Unexpected admission error: #{admitted_result.inspect}"
    expect(admitted_result).to be_an(Array)
    action = admitted_result.sole.action

    corrected = !results[:corrected].is_a?(Exception)
    if corrected
      expect(SponsorCompCorrection.count).to eq(1)
      root.reload
      expect(root).to be_cancelled
      expect(action.result_accepted?).to be(false)
    else
      expect(action.result_accepted?).to be(true), "Neither correction nor admit succeeded: #{results.inspect}"
      expect(results[:corrected]).to be_a(Sponsors::PackageManager::Invalid)
      expect(results[:corrected].message).to match(/admitted/)
    end
  ensure
    release << true if release
    Timeout.timeout(12) { [t_correct, t_admit].compact.each(&:join) }
  end
end

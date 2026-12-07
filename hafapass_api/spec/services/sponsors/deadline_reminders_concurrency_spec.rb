# frozen_string_literal: true

require "rails_helper"
require "timeout"

RSpec.describe Sponsors::DeadlineReminders, :non_transactional do
  include ActiveSupport::Testing::TimeHelpers

  self.use_transactional_tests = false

  around do |example|
    previous = ENV[described_class::ENV_FLAG]
    ENV[described_class::ENV_FLAG] = "true"
    example.run
  ensure
    previous.nil? ? ENV.delete(described_class::ENV_FLAG) : ENV[described_class::ENV_FLAG] = previous
  end

  before do
    @deadline = 3.days.from_now.change(usec: 0)
    @event = create(:event, :published, starts_at: @deadline + 1.day)
    @actor = create(:user)
    organization = @event.organization
    create(:organization_membership, organization: organization, user: @actor, role: :manager)
    sponsor = organization.sponsors.create!(name: "Demo Sponsor", contact_email: "contact@example.test")
    type = create(:ticket_type, :free, event: @event, quantity_available: 4)
    @hold = type.inventory_allocations.build
    InventoryAllocationManager.new(@hold).save!(name: "Sponsor block", purpose: "sponsor", quantity: 2)
    allow(Sponsors::PackageManager).to receive(:linking_enabled?).and_return(true)
    @package = organization.sponsor_packages.create!(name: "Demo Package", sponsor: sponsor, event: @event,
      claim_deadline_at: @deadline)
    manager = Sponsors::PackageManager.new(@package, actor: @actor)
    manager.link!(@hold)
    manager.open!
    @run_at = @deadline - 12.hours
  end

  def in_second_connection(&work)
    pids = Queue.new
    worker = Thread.new do
      Thread.current.report_on_exception = false
      ApplicationRecord.connection_pool.with_connection do |connection|
        pids << connection.select_value("SELECT pg_backend_pid()")
        work.call
      end
    end
    [worker, Timeout.timeout(5) { pids.pop }]
  end

  def wait_until_blocked(owner_pid, worker, worker_pid)
    observer = ApplicationRecord.connection
    Timeout.timeout(5) do
      until observer.select_value("SELECT #{owner_pid} = ANY(pg_blocking_pids(#{worker_pid}))")
        raise "Contender finished before blocking: #{worker.value.inspect}" unless worker.alive?

        Thread.pass
      end
    end
  end

  it "journals one reminder when two workers race on the same package" do
    contender = nil
    first = nil
    ApplicationRecord.transaction do
      first = described_class.journal!(@package.id, at: @run_at)
      owner_pid = ApplicationRecord.connection.select_value("SELECT pg_backend_pid()")
      contender, contender_pid = in_second_connection { described_class.journal!(@package.id, at: @run_at) }
      expect(contender_pid).not_to eq(owner_pid)
      wait_until_blocked(owner_pid, contender, contender_pid)
    end

    expect(first.first).to eq(:journaled)
    expect(Timeout.timeout(5) { contender.value }).to eq([:already_sent, nil])
    expect(MessageDelivery.where(sponsor_package_id: @package.id).count).to eq(1)
    expect(@package.reload.reminder_24h_sent_at).to be_present
  ensure
    contender&.join(5)
  end

  it "rereads an extension committed while the reminder waits for the package lock" do
    later = @deadline + 2.days
    contender = nil
    ApplicationRecord.transaction do
      @package.lock!("FOR NO KEY UPDATE")
      owner_pid = ApplicationRecord.connection.select_value("SELECT pg_backend_pid()")
      contender, contender_pid = in_second_connection { described_class.journal!(@package.id, at: @run_at) }
      wait_until_blocked(owner_pid, contender, contender_pid)
      @package.update!(claim_deadline_at: later)
    end

    expect(Timeout.timeout(5) { contender.value }).to eq([:not_due, nil])
    expect(MessageDelivery.where(sponsor_package_id: @package.id)).to be_empty
  ensure
    contender&.join(5)
  end
end

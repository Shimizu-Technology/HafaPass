# frozen_string_literal: true

require "rails_helper"
require "timeout"

RSpec.describe Sponsors::CompIssuer, :non_transactional do
  self.use_transactional_tests = false

  before do
    @event = create(:event, :published, max_capacity: 10)
    @type = create(:ticket_type, :free, event: @event, quantity_available: 10)
    @actor = create(:user)
    organization = @event.organization
    create(:organization_membership, organization: organization, user: @actor, role: :manager)
    sponsor = organization.sponsors.create!(name: "Demo Sponsor")
    @package = organization.sponsor_packages.create!(name: "Demo Package", sponsor: sponsor, event: @event,
      claim_deadline_at: 1.day.from_now)
    @hold = @type.inventory_allocations.build
    InventoryAllocationManager.new(@hold).save!(name: "Sponsor block", quantity: 4, purpose: "sponsor")
    allow(Sponsors::PackageManager).to receive(:linking_enabled?).and_return(true)
    Sponsors::PackageManager.new(SponsorPackage.find(@package.id), actor: @actor).link!(@hold)
    Sponsors::PackageManager.new(SponsorPackage.find(@package.id), actor: @actor).open!
  end

  def issue(key, quantity, name: "Demo Guest")
    described_class.call(package: SponsorPackage.find(@package.id), actor: User.find(@actor.id), idempotency_key: key,
      recipients: [{ name: name, email: "guest@example.invalid", lines: [{ allocation_id: @hold.id, quantity: quantity }] }])
  rescue Sponsors::PackageManager::Invalid, CheckoutAttempt::Conflict => error
    error
  end

  # Holds the record's row lock on this connection while each contender, on its
  # own connection, is observed blocked before the next one starts.
  def with_blocked_contenders(record, *contenders)
    workers = []
    ApplicationRecord.transaction do
      record.lock!("FOR NO KEY UPDATE")
      observer = ApplicationRecord.connection
      owner_pid = observer.select_value("SELECT pg_backend_pid()")
      contenders.each do |contender|
        pids = Queue.new
        worker = Thread.new do
          Thread.current.report_on_exception = false
          ApplicationRecord.connection_pool.with_connection do |connection|
            pids << connection.select_value("SELECT pg_backend_pid()")
            contender.call
          end
        end
        workers << worker
        worker_pid = Timeout.timeout(5) { pids.pop }
        expect(worker_pid).not_to eq(owner_pid)
        Timeout.timeout(5) do
          until observer.select_value("SELECT cardinality(pg_blocking_pids(#{worker_pid})) > 0")
            raise "Contender finished before blocking: #{worker.value.inspect}" unless worker.alive?

            Thread.pass
          end
        end
      end
      yield if block_given?
    end
    workers.map { |worker| Timeout.timeout(10) { worker.value } }
  ensure
    workers&.each { |worker| worker.join(5) }
  end

  it "serializes two keys on the last units so exactly one issuance commits" do
    outcomes = with_blocked_contenders(@event, -> { issue("second", 3, name: "Second Guest") }) do
      expect(issue("first", 3, name: "First Guest").orders.size).to eq(1)
    end

    expect(outcomes.sole).to be_a(Sponsors::PackageManager::Invalid)
    expect(outcomes.sole.message).to match(/not enough unassigned tickets/)
    expect(@hold.reload).to have_attributes(issued_quantity: 3, released_quantity: 0)
    expect(Order.where(source: "sponsor_comp").pluck(:buyer_name)).to eq(["First Guest"])
    expect(Ticket.where(inventory_allocation_id: @hold.id).count).to eq(3)
    expect(CheckoutAttempt.pluck(:status)).to contain_exactly("reserved", "rejected")
  end

  it "lets a concurrent same-key request wait for the owner and replay its committed orders" do
    first, second = with_blocked_contenders(@event, -> { issue("shared", 2) }, -> { issue("shared", 2) })

    expect(first.replayed).to be(false)
    expect(second.replayed).to be(true)
    expect(second.orders.map(&:id)).to eq(first.orders.map(&:id))
    expect(@hold.reload.issued_quantity).to eq(2)
    expect(Order.where(source: "sponsor_comp").count).to eq(1)
    expect(MessageDelivery.where(template: "order_confirmation").count).to eq(1)
  end

  it "rechecks the package after waiting, so a close committed first stops the issuance" do
    outcomes = with_blocked_contenders(@event, -> { issue("late", 1) }) do
      Sponsors::PackageManager.new(SponsorPackage.find(@package.id), actor: @actor).close!
    end

    expect(outcomes.sole).to be_a(Sponsors::PackageManager::Invalid)
    expect(outcomes.sole.message).to match(/closed to new comps/)
    expect(@hold.reload.issued_quantity).to eq(0)
    expect(Order.count).to eq(0)
  end
end

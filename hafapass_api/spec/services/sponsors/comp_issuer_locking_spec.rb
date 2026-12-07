# frozen_string_literal: true

require "rails_helper"
require "timeout"

RSpec.describe Sponsors::CompIssuer, :non_transactional do
  include ActiveJob::TestHelper

  self.use_transactional_tests = false

  before do
    # Jobs left by earlier examples in this process must not count as ours.
    clear_enqueued_jobs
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

  def enqueued_delivery_ids
    MessageDeliveryJob.queue_adapter.enqueued_jobs.select { |job| job["job_class"] == "MessageDeliveryJob" }
      .map { |job| job["arguments"].first }
  end

  # Holds the record's row lock on this connection while each contender, on its
  # own connection, is observed blocked before the next one starts. Each
  # contender runs and commits its own transaction; nothing joins this one.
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

  it "serializes two keys on the last units so exactly one issuance commits and only it enqueues mail" do
    first, second = with_blocked_contenders(@event, -> { issue("first", 3, name: "First Guest") },
      -> { issue("second", 3, name: "Second Guest") })

    expect(first.orders.size).to eq(1)
    expect(second).to be_a(Sponsors::PackageManager::Invalid)
    expect(second.message).to match(/not enough unassigned tickets/)
    expect(@hold.reload).to have_attributes(issued_quantity: 3, released_quantity: 0)
    expect(Order.where(source: "sponsor_comp").pluck(:buyer_name)).to eq(["First Guest"])
    expect(Ticket.where(inventory_allocation_id: @hold.id).count).to eq(3)
    expect(CheckoutAttempt.pluck(:status)).to contain_exactly("reserved", "rejected")
    expect(enqueued_delivery_ids).to eq(MessageDelivery.where(order: first.orders).pluck(:id))
  end

  it "serializes with a public sale on an active tier and stamps the price that is active after waiting" do
    tier = create(:pricing_tier, ticket_type: @type, name: "Early", price_cents: 1500, quantity_limit: 1, position: 0)
    @type.update!(price_cents: 4000)
    sale = lambda do
      Commerce::OrderCreator.call(event: Event.find(@event.id), line_items: [{ ticket_type_id: @type.id, quantity: 1 }],
        buyer_email: "buyer@example.invalid", buyer_name: "Public Buyer", payment_required: false).order
    end

    sold, comp = with_blocked_contenders(@event, sale, -> { issue("tiered", 2) })

    expect(sold.order_items.sole).to have_attributes(pricing_tier_id: tier.id, unit_price_cents: 1500, face_value_cents: nil)
    expect(comp.orders.sole.order_items.sole).to have_attributes(pricing_tier_id: nil, unit_price_cents: 0, face_value_cents: 4000)
    expect(comp.orders.sole.tickets.pluck(:face_value_cents)).to eq([4000, 4000])
    expect(tier.reload.quantity_sold).to eq(1)
    expect(@type.reload.quantity_sold).to eq(3)
    expect(@hold.reload.issued_quantity).to eq(2)
  end

  it "loses to a deadline sweep committed first and leaves the whole hold released" do
    deadline = 1.second.ago
    sweep = -> { Sponsors::PackageManager.release_due!(@hold.id, package_id: @package.id, due_at: Time.current) }

    issued, swept = with_blocked_contenders(@event, -> { issue("swept", 1) }, sweep) do
      SponsorPackage.where(id: @package.id).update_all(claim_deadline_at: deadline)
    end

    expect(issued).to be_a(Sponsors::PackageManager::Invalid)
    expect(issued.message).to match(/closed to new comps/)
    expect(swept).not_to be_a(Exception)
    expect(@hold.reload).to have_attributes(issued_quantity: 0, released_quantity: 4)
    expect(Order.count).to eq(0)
  end

  it "serializes with a manual release so issued and released stock never exceed the hold" do
    release = -> { Sponsors::PackageManager.new(SponsorPackage.find(@package.id), actor: User.find(@actor.id)).release!(InventoryAllocation.find(@hold.id)) }

    issued, released = with_blocked_contenders(@event, -> { issue("before-release", 3) }, release)

    expect(issued.orders.sole.tickets.count).to eq(3)
    expect(released).not_to be_a(Exception)
    expect(@hold.reload).to have_attributes(issued_quantity: 3, released_quantity: 1, remaining_quantity: 0)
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

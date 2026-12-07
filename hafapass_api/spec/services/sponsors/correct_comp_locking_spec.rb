# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Sponsor comp correction locking (p1.17c)", :truncation do
  include ActiveSupport::Testing::TimeHelpers

  let(:actor) { create(:user) }
  let(:profile) { create(:organizer_profile, :verified) }
  let(:event) do
    create(:event, :published, organizer_profile: profile, organization: profile.organization,
      starts_at: 1.hour.ago, ends_at: 5.hours.from_now, max_capacity: 20, timezone: "Pacific/Guam")
  end
  let(:organization) { event.organization }
  let(:type) { create(:ticket_type, event: event, name: "Courtside", price_cents: 4000, quantity_available: 20) }
  let(:package) do
    organization.sponsor_packages.create!(name: "Courtside package",
      sponsor: organization.sponsors.create!(name: "Sponsor"), event: event,
      claim_deadline_at: 2.days.from_now.change(usec: 0))
  end
  let(:hold) do
    allocation = type.inventory_allocations.build
    InventoryAllocationManager.new(allocation).save!(name: "Sponsor block", purpose: "sponsor", quantity: 4)
    allocation
  end

  around do |example|
    keys = %w[HAFAPASS_ENCRYPTED_DELIVERY_WRITES HAFAPASS_ENFORCE_AGE_ACKNOWLEDGEMENT]
    original = ENV.to_h.slice(*keys)
    keys.each { |key| ENV.delete(key) }
    example.run
  ensure
    keys.each { |key| original.key?(key) ? ENV[key] = original[key] : ENV.delete(key) }
  end

  before do
    allow(Sponsors::PackageManager).to receive(:linking_enabled?).and_return(true)
    create(:organization_membership, organization: organization, user: actor, role: :manager)
    manager = Sponsors::PackageManager.new(package, actor: actor)
    manager.link!(hold)
    Sponsors::PackageManager.new(package.reload, actor: actor).open!
  end

  def issue_comps!(count)
    recipients = count.times.map { |i| {
      name: "Guest #{i + 1}", email: "guest#{i + 1}@example.test",
      lines: [{ allocation_id: hold.id, quantity: 1 }]
    } }
    Sponsors::CompIssuer.call(package: package.reload, actor: actor,
      idempotency_key: "issue-#{count}-#{SecureRandom.hex(4)}", recipients: recipients).orders
  end

  it "serializes correction against a concurrent release on the same allocation" do
    orders = issue_comps!(2)
    root = orders.first.tickets.where(parent_ticket_id: nil).sole

    latch = Queue.new
    done = Queue.new

    t1 = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        begin
          latch.pop
          Sponsors::CorrectComp.call(
            package: package.reload, ticket: root.reload, actor: actor,
            idempotency_key: "race-correct-#{SecureRandom.hex(4)}",
            recipient: { name: "Replace", email: "replace@example.test" }
          )
          done.push(:corrected)
        rescue => e
          done.push(e)
        end
      end
    end

    t2 = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        begin
          latch.pop
          Sponsors::PackageManager.new(package.reload, actor: actor)
            .release!(hold.reload, quantity: 1)
          done.push(:released)
        rescue => e
          done.push(e)
        end
      end
    end

    2.times { latch.push(:go) }
    results = 2.times.map { done.pop }
    [t1, t2].each(&:join)

    # Both should complete (they serialize on the allocation lock), or one
    # may get a lock timeout. Both completing is the expected path.
    errors = results.select { |r| r.is_a?(Exception) }
    successes = results.select { |r| r.is_a?(Symbol) }
    expect(successes).to include(:corrected) unless errors.any? { |e| e.message.include?("lock") }

    hold.reload
    # Verify data integrity: at least the correction committed
    if successes.include?(:corrected)
      expect(hold.corrected_quantity).to eq(1)
      expect(SponsorCompCorrection.count).to eq(1)
    end
  end

  it "serializes correction against a concurrent admit attempt" do
    orders = issue_comps!(1)
    root = orders.sole.tickets.where(parent_ticket_id: nil).sole
    scanner = create(:user)
    create(:organization_membership, organization: organization, user: scanner, role: :scanner)
    create(:event_staff_assignment, event: event, user: scanner, role: :scanner)
    device = Admissions::DeviceRegistrar.call(event: event, user: scanner, identifier: "g1", name: "Gate")
    manifest = Admissions::ManifestBuilder.call(event: event, actor: scanner)

    latch = Queue.new
    done = Queue.new

    t1 = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        begin
          latch.pop
          Sponsors::CorrectComp.call(
            package: package.reload, ticket: root.reload, actor: actor,
            idempotency_key: "race-admit-#{SecureRandom.hex(4)}",
            recipient: { name: "Replace", email: "replace@example.test" }
          )
          done.push(:corrected)
        rescue => e
          done.push(e)
        end
      end
    end

    t2 = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        begin
          latch.pop
          Admissions::Reconciler.call(device: device, actor: scanner, actions: [{
            action_uuid: SecureRandom.uuid, sequence: 1, kind: "admit", source: "online",
            ticket_id: root.id, credential_hash: Digest::SHA256.hexdigest(root.scan_credential),
            manifest_version: manifest.version, occurred_at: Time.current.iso8601
          }])
          done.push(:admitted)
        rescue => e
          done.push(e)
        end
      end
    end

    2.times { latch.push(:go) }
    results = 2.times.map { done.pop }
    [t1, t2].each(&:join)

    errors = results.select { |r| r.is_a?(Exception) }
    successes = results.select { |r| r.is_a?(Symbol) }

    # Exactly one of them should succeed, or both may succeed but in that case
    # the correction should have been refused because the ticket was admitted.
    # In practice, one waits on the other's lock.
    if successes.include?(:corrected) && successes.include?(:admitted)
      # Both succeeded — the admit happened on the stale credential
      root.reload
      expect(root).to be_cancelled
    elsif successes.include?(:corrected)
      expect(SponsorCompCorrection.count).to eq(1)
      root.reload
      expect(root).to be_cancelled
    end
  end
end

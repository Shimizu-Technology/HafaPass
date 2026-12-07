# frozen_string_literal: true

require "rails_helper"

RSpec.describe Sponsors::CorrectComp do
  include ActiveSupport::Testing::TimeHelpers

  let(:actor) { create(:user) }
  let(:profile) { create(:organizer_profile, :verified) }
  let(:event) do
    create(:event, :published, organizer_profile: profile, organization: profile.organization,
      starts_at: 1.hour.ago, ends_at: 5.hours.from_now, max_capacity: 20,
      age_restriction: :twenty_one_plus, timezone: "Pacific/Guam")
  end
  let(:organization) { event.organization }
  let(:type) { create(:ticket_type, event: event, name: "Courtside", price_cents: 4000, quantity_available: 20) }
  let(:package) do
    organization.sponsor_packages.create!(name: "Courtside package",
      sponsor: organization.sponsors.create!(name: "Island Sponsor"),
      event: event, claim_deadline_at: 2.days.from_now.change(usec: 0))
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
      idempotency_key: "issue-#{count}", recipients: recipients).orders
  end

  def correct!(ticket, key: "correct-1", name: "Replacement", email: "replace@example.test")
    described_class.call(package: package.reload, ticket: ticket, actor: actor,
      idempotency_key: key, recipient: { name: name, email: email })
  end

  it "corrects an unadmitted comp and replaces with a new recipient" do
    orders = issue_comps!(1)
    root = orders.sole.tickets.where(parent_ticket_id: nil).sole

    result = correct!(root)

    expect(result.replayed).to be false
    expect(result.correction).to be_a(SponsorCompCorrection)
    expect(result.correction.old_ticket_id).to eq(root.id)
    expect(result.replacement_order).to be_a(Order)
    expect(result.replacement_order.source).to eq("sponsor_comp")
    expect(result.replacement_order.buyer_name).to eq("Replacement")
    expect(result.replacement_order.buyer_email).to eq("replace@example.test")

    root.reload
    expect(root).to be_cancelled
    expect(root.cancellation_reason).to eq("comp_corrected")

    hold.reload
    expect(hold.corrected_quantity).to eq(1)
    expect(hold.issued_quantity).to eq(1) # Preserved — correction reuses the slot
    expect(hold.released_quantity).to eq(0)
  end

  it "replays the correction with the same idempotency key" do
    orders = issue_comps!(1)
    root = orders.sole.tickets.where(parent_ticket_id: nil).sole
    first = correct!(root)

    replay = correct!(root, key: "correct-1")

    expect(replay.replayed).to be true
    expect(replay.replacement_order.id).to eq(first.replacement_order.id)
    expect(replay.correction.id).to eq(first.correction.id)
  end

  it "rejects a conflicting payload on the same key" do
    orders = issue_comps!(1)
    root = orders.sole.tickets.where(parent_ticket_id: nil).sole
    correct!(root)

    expect {
      correct!(root, key: "correct-1", name: "Different")
    }.to raise_error(CheckoutAttempt::RequestMismatch)
  end

  it "refuses correction when a ticket has been admitted" do
    orders = issue_comps!(1)
    root = orders.sole.tickets.where(parent_ticket_id: nil).sole
    # Stamp first_admitted_at directly to simulate a completed admission
    root.update_columns(first_admitted_at: Time.current, status: Ticket.statuses[:checked_in], checked_in_at: Time.current)

    expect { correct!(root.reload) }.to raise_error(Sponsors::PackageManager::Invalid, /admitted/)
  end

  it "refuses correction when a child ticket was admitted then undone" do
    pass_type = create(:ticket_type, event: event, name: "Pass", price_cents: 10_000,
      quantity_available: 20, is_pass: true)
    night_event = create(:event, :published, organizer_profile: profile,
      organization: organization, starts_at: 1.day.from_now, ends_at: 2.days.from_now, max_capacity: 20)
    TicketTypeIncludedEvent.create!(ticket_type: pass_type, included_event: night_event)
    pass_hold = pass_type.inventory_allocations.build
    InventoryAllocationManager.new(pass_hold).save!(name: "Pass block", purpose: "sponsor", quantity: 4)

    # Need a separate package for the pass type
    pass_package = organization.sponsor_packages.create!(name: "Pass package",
      sponsor: package.sponsor, event: event, claim_deadline_at: 2.days.from_now.change(usec: 0))
    Sponsors::PackageManager.new(pass_package, actor: actor).link!(pass_hold)
    Sponsors::PackageManager.new(pass_package.reload, actor: actor).open!

    result = Sponsors::CompIssuer.call(package: pass_package.reload, actor: actor,
      idempotency_key: "pass-issue", recipients: [{
        name: "PassGuest", email: "passguest@example.test",
        lines: [{ allocation_id: pass_hold.id, quantity: 1 }]
      }])
    root = result.orders.sole.tickets.where(parent_ticket_id: nil).sole
    child = root.child_tickets.first
    expect(child).to be_present

    scanner = create(:user)
    create(:organization_membership, organization: organization, user: scanner, role: :scanner)
    create(:event_staff_assignment, event: night_event, user: scanner, role: :scanner)
    device = Admissions::DeviceRegistrar.call(event: night_event, user: scanner, identifier: "g2", name: "Gate")
    manifest = Admissions::ManifestBuilder.call(event: night_event, actor: scanner)
    admit_action = Admissions::Reconciler.call(device: device, actor: scanner, actions: [{
      action_uuid: SecureRandom.uuid, sequence: 1, kind: "admit", source: "online",
      ticket_id: child.id, credential_hash: Digest::SHA256.hexdigest(child.scan_credential),
      manifest_version: manifest.version, occurred_at: Time.current.iso8601
    }]).sole.action

    Admissions::Reconciler.call(device: device, actor: scanner, actions: [{
      action_uuid: SecureRandom.uuid, sequence: 2, kind: "reverse", source: "online",
      ticket_id: child.id, credential_hash: Digest::SHA256.hexdigest(child.scan_credential),
      manifest_version: manifest.version, occurred_at: Time.current.iso8601,
      reverses_action_uuid: admit_action.action_uuid
    }])

    expect {
      described_class.call(package: pass_package.reload, ticket: root, actor: actor,
        idempotency_key: "correct-pass", recipient: { name: "New", email: "new@example.test" })
    }.to raise_error(Sponsors::PackageManager::Invalid, /admitted/)
  end

  it "issues all four units then corrects one — issued 4, released 0, net 4, remaining 0, 1 correction, no return" do
    orders = issue_comps!(4)
    roots = orders.map { |o| o.tickets.where(parent_ticket_id: nil).sole }

    result = correct!(roots.first)
    expect(result.replayed).to be false

    hold.reload
    expect(hold.issued_quantity).to eq(4)   # Preserved — correction reuses the slot
    expect(hold.released_quantity).to eq(0)
    expect(hold.corrected_quantity).to eq(1)
    cancelled_tickets = hold.tickets.cancelled
    comp_corrected = cancelled_tickets.where(cancellation_reason: "comp_corrected")
    normal_returns = cancelled_tickets.where.not(cancellation_reason: "comp_corrected")
    expect(comp_corrected.count).to eq(1)
    expect(normal_returns.count).to eq(0)
    expect(hold.remaining_quantity).to eq(0)
    expect(SponsorCompCorrection.count).to eq(1)

    # Replay returns the same result
    replay = correct!(roots.first)
    expect(replay.replayed).to be true
    expect(SponsorCompCorrection.count).to eq(1)
  end

  it "preserves old face value snapshot and calculates new face value" do
    create(:pricing_tier, :time_based, ticket_type: type, name: "Early", price_cents: 3500)
    orders = issue_comps!(1)
    root = orders.sole.tickets.where(parent_ticket_id: nil).sole
    old_fv = root.face_value_cents

    result = correct!(root)
    correction = result.correction

    expect(correction.old_face_value_cents).to eq(old_fv)
    expect(correction.replacement_face_value_cents).to be_present
  end

  it "revokes guest access on the original order" do
    orders = issue_comps!(1)
    root = orders.sole.tickets.where(parent_ticket_id: nil).sole
    order = root.order.reload
    original_version = order.guest_access_version

    correct!(root)
    order.reload
    expect(order.guest_access_revoked_at).to be_present
    expect(order.guest_access_version).to be > original_version
  end

  it "refuses correction without both manage_inventory and manage_attendees" do
    viewer = create(:user)
    create(:organization_membership, organization: organization, user: viewer, role: :scanner)
    create(:event_staff_assignment, event: event, user: viewer, role: :scanner)
    orders = issue_comps!(1)
    root = orders.sole.tickets.where(parent_ticket_id: nil).sole

    expect {
      described_class.call(package: package.reload, ticket: root, actor: viewer,
        idempotency_key: "viewer-correct", recipient: { name: "New", email: "new@example.test" })
    }.to raise_error(Sponsors::PackageManager::Forbidden)
  end

  it "allows correction after cutoff" do
    orders = issue_comps!(1)
    root = orders.sole.tickets.where(parent_ticket_id: nil).sole

    travel_to(3.days.from_now) do
      result = correct!(root, key: "after-cutoff")
      expect(result.replayed).to be false
      expect(result.replacement_order).to be_persisted
    end
  end

  it "retains guest access when the original order has other unaffected tickets" do
    recipients = [{
      name: "Guest A", email: "a@example.test",
      lines: [{ allocation_id: hold.id, quantity: 2 }]
    }]
    result = Sponsors::CompIssuer.call(package: package.reload, actor: actor,
      idempotency_key: "multi-ticket", recipients: recipients)
    order = result.orders.sole
    roots = order.tickets.where(parent_ticket_id: nil).order(:id).to_a
    expect(roots.size).to eq(2)

    correct!(roots.first, key: "multi-ticket-guest-access")

    order.reload
    expect(order.guest_access_revoked_at).to be_nil
    expect(roots.first.reload).to be_cancelled
    expect(roots.second.reload).to be_issued
  end

  it "succeeds when the event is at max capacity" do
    event.update!(max_capacity: 4)
    orders = issue_comps!(4)
    root = orders.first.tickets.where(parent_ticket_id: nil).sole

    result = correct!(root, key: "at-capacity")
    expect(result.replayed).to be false
    expect(result.replacement_order).to be_persisted
  end

  it "reports correct counters on InventoryAllocation#report after correction" do
    orders = issue_comps!(4)
    root = orders.first.tickets.where(parent_ticket_id: nil).sole
    correct!(root, key: "report-counters")

    report = hold.reload.report
    expect(report[:issued_quantity]).to eq(4)
    expect(report[:released_quantity]).to eq(0)
    expect(report[:returned_quantity]).to eq(0)
    expect(report[:net_issued_quantity]).to eq(4)
    expect(report[:remaining_quantity]).to eq(0)
    expect(report[:corrected_quantity]).to eq(1)
  end
end

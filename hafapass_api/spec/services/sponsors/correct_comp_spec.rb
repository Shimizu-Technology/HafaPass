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

    device = Admissions::DeviceRegistrar.call(event: night_event, user: actor, identifier: "g2", name: "Gate")
    manifest = Admissions::ManifestBuilder.call(event: night_event, actor: actor)
    admit_action = Admissions::Reconciler.call(device: device, actor: actor, actions: [{
      action_uuid: SecureRandom.uuid, sequence: 1, kind: "admit", source: "online",
      ticket_id: child.id, credential_hash: Digest::SHA256.hexdigest(child.scan_credential),
      manifest_version: manifest.version, occurred_at: Time.current.iso8601
    }]).sole.action
    expect(admit_action).to be_result_accepted

    reverse_action = Admissions::Reconciler.call(device: device, actor: actor, actions: [{
      action_uuid: SecureRandom.uuid, sequence: 2, kind: "reverse", source: "online",
      ticket_id: child.id, credential_hash: Digest::SHA256.hexdigest(child.scan_credential),
      manifest_version: manifest.version, occurred_at: Time.current.iso8601,
      reverses_action_uuid: admit_action.action_uuid
    }]).sole.action
    expect(reverse_action).to be_result_accepted

    child.reload
    expect(child).not_to be_checked_in
    expect(child).to be_previously_admitted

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
    tier = create(:pricing_tier, :time_based, ticket_type: type, name: "Early", price_cents: 3500)
    orders = issue_comps!(1)
    root = orders.sole.tickets.where(parent_ticket_id: nil).sole
    expect(root.face_value_cents).to eq(3500)

    tier.update!(price_cents: 4500)

    result = correct!(root)
    correction = result.correction
    replacement_root = result.replacement_order.tickets.where(parent_ticket_id: nil).sole

    expect(root.reload.face_value_cents).to eq(3500)
    expect(replacement_root.face_value_cents).to eq(4500)
    expect(correction.old_face_value_cents).to eq(3500)
    expect(correction.replacement_face_value_cents).to eq(4500)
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

  it "keeps corrected originals out of returned_quantity after privacy erasure clears cancellation_reason" do
    orders = issue_comps!(4)
    root = orders.first.tickets.where(parent_ticket_id: nil).sole
    correct!(root, key: "erasure-regression")

    # Privacy erasure clears cancellation_reason on the cancelled original ticket.
    root.update_columns(cancellation_reason: nil, holder_email: nil, attendee_email: nil, attendee_name: nil)

    report = hold.reload.report
    expect(report[:issued_quantity]).to eq(4)
    expect(report[:returned_quantity]).to eq(0)
    expect(report[:net_issued_quantity]).to eq(4)
    expect(report[:remaining_quantity]).to eq(0)
    expect(report[:corrected_quantity]).to eq(1)
  end

  it "rejects correction when the selling event is cancelled" do
    orders = issue_comps!(1)
    root = orders.sole.tickets.where(parent_ticket_id: nil).sole
    event.update!(status: :cancelled)

    expect {
      correct!(root, key: "cancelled-event")
    }.to raise_error(Sponsors::PackageManager::Invalid, /cancelled event/i)
  end

  it "counts a correction chain as one slot under the live-pilot inventory cap (at cap and 1 below cap)" do
    allow(Rails.env).to receive(:production?).and_return(true)
    pilot_event = create(:event, :published, organizer_profile: profile, organization: organization,
      starts_at: 1.day.from_now, ends_at: 1.day.from_now + 3.hours, max_capacity: 20, timezone: "Pacific/Guam")
    pilot_type = create(:ticket_type, :free, event: pilot_event, name: "Pilot GA", quantity_available: 20)
    pilot_hold = pilot_type.inventory_allocations.build
    InventoryAllocationManager.new(pilot_hold).save!(name: "Pilot block", purpose: "sponsor", quantity: 4)
    pilot_package = organization.sponsor_packages.create!(name: "Pilot package", sponsor: package.sponsor,
      event: pilot_event, claim_deadline_at: 2.days.from_now.change(usec: 0))
    Sponsors::PackageManager.new(pilot_package, actor: actor).link!(pilot_hold)
    Sponsors::PackageManager.new(pilot_package.reload, actor: actor).open!

    run = create_live_pilot_run(event: pilot_event, inventory_cap: 2).fetch(:run)

    # Issue 1 comp (1 below cap of 2) and correct it
    issued = Sponsors::CompIssuer.call(package: pilot_package.reload, actor: actor,
      idempotency_key: "pilot-issue-1",
      recipients: [{ name: "Pilot Guest 1", email: "p1@example.test", lines: [{ allocation_id: pilot_hold.id, quantity: 1 }] }]).orders
    root1 = issued.sole.tickets.where(parent_ticket_id: nil).sole
    expect(LivePilot.committed_ticket_quantity(pilot_event)).to eq(1)

    res1 = described_class.call(package: pilot_package.reload, ticket: root1, actor: actor,
      idempotency_key: "pilot-correct-1", recipient: { name: "Pilot Replacement 1", email: "pr1@example.test" })
    expect(res1.replacement_order).to be_persisted
    expect(LivePilot.committed_ticket_quantity(pilot_event)).to eq(1)

    # Ordinary issuance of 1 more unit still succeeds (reaches cap of 2)
    issued2 = Sponsors::CompIssuer.call(package: pilot_package.reload, actor: actor,
      idempotency_key: "pilot-issue-2",
      recipients: [{ name: "Pilot Guest 2", email: "p2@example.test", lines: [{ allocation_id: pilot_hold.id, quantity: 1 }] }]).orders
    root2 = issued2.sole.tickets.where(parent_ticket_id: nil).sole
    expect(LivePilot.committed_ticket_quantity(pilot_event)).to eq(2)

    # Ordinary issuance beyond cap is still blocked
    expect {
      LivePilot.enforce_inventory_cap!(event: pilot_event, requested_quantity: 1)
    }.to raise_error(LivePilot::InventoryLimitError)

    # Correction at cap succeeds and keeps committed count at cap
    res2 = described_class.call(package: pilot_package.reload, ticket: root2, actor: actor,
      idempotency_key: "pilot-correct-2", recipient: { name: "Pilot Replacement 2", email: "pr2@example.test" })
    expect(res2.replacement_order).to be_persisted
    expect(LivePilot.committed_ticket_quantity(pilot_event)).to eq(2)
    expect(run.inventory_cap).to eq(2)
  end

  it "issues replacement pass children only for original active child slots when a new night was added" do
    pass_type = create(:ticket_type, event: event, name: "Two-Night Pass", price_cents: 10_000,
      quantity_available: 20, is_pass: true)
    night_a = create(:event, :published, organizer_profile: profile, organization: organization,
      starts_at: 1.day.from_now, ends_at: 1.day.from_now + 3.hours, max_capacity: 20)
    night_b = create(:event, :published, organizer_profile: profile, organization: organization,
      starts_at: 2.days.from_now, ends_at: 2.days.from_now + 3.hours, max_capacity: 1)
    TicketTypeIncludedEvent.create!(ticket_type: pass_type, included_event: night_a)

    # Fill night_b to max capacity before adding it to the pass type
    night_b_type = create(:ticket_type, :free, event: night_b, quantity_available: 1)
    night_b_order = create(:order, :completed, event: night_b, total_cents: 0, subtotal_cents: 0,
      service_fee_cents: 0, discount_cents: 0)
    night_b_item = create(:order_item, order: night_b_order, ticket_type: night_b_type, quantity: 1, unit_price_cents: 0)
    create(:ticket, order: night_b_order, order_item: night_b_item, ticket_type: night_b_type, event: night_b)

    pass_hold = pass_type.inventory_allocations.build
    InventoryAllocationManager.new(pass_hold).save!(name: "Pass block", purpose: "sponsor", quantity: 1)
    pass_package = organization.sponsor_packages.create!(name: "Pass pkg", sponsor: package.sponsor,
      event: event, claim_deadline_at: 2.days.from_now.change(usec: 0))
    Sponsors::PackageManager.new(pass_package, actor: actor).link!(pass_hold)
    Sponsors::PackageManager.new(pass_package.reload, actor: actor).open!

    issued = Sponsors::CompIssuer.call(package: pass_package.reload, actor: actor,
      idempotency_key: "pass-slots-issue",
      recipients: [{ name: "Pass Holder", email: "holder@example.test", lines: [{ allocation_id: pass_hold.id, quantity: 1 }] }])
    root = issued.orders.sole.tickets.where(parent_ticket_id: nil).sole
    expect(root.child_tickets.pluck(:event_id)).to eq([night_a.id])

    # Add night_b to the pass type without running sync
    TicketTypeIncludedEvent.create!(ticket_type: pass_type, included_event: night_b)

    night_a_gen = night_a.reload.admission_manifest_generation
    result = described_class.call(package: pass_package.reload, ticket: root, actor: actor,
      idempotency_key: "pass-slots-correct", recipient: { name: "New Holder", email: "newholder@example.test" })
    replacement_root = result.replacement_order.tickets.where(parent_ticket_id: nil).sole

    expect(replacement_root.pass_night_event_ids).to eq([night_a.id])
    expect(replacement_root.child_tickets.pluck(:event_id)).to eq([night_a.id])
    expect(night_b.tickets.where(status: :issued).count).to eq(1)
    expect(night_a.reload.admission_manifest_generation).to eq(night_a_gen + 1)
  end

  it "preserves cancellation metadata on already-cancelled pass children while rotating credentials" do
    pass_type = create(:ticket_type, event: event, name: "Multi Pass", price_cents: 10_000,
      quantity_available: 20, is_pass: true)
    night_a = create(:event, :published, organizer_profile: profile, organization: organization,
      starts_at: 1.day.from_now, ends_at: 1.day.from_now + 3.hours, max_capacity: 20)
    night_b = create(:event, :published, organizer_profile: profile, organization: organization,
      starts_at: 2.days.from_now, ends_at: 2.days.from_now + 3.hours, max_capacity: 20)
    TicketTypeIncludedEvent.create!(ticket_type: pass_type, included_event: night_a)
    TicketTypeIncludedEvent.create!(ticket_type: pass_type, included_event: night_b)

    pass_hold = pass_type.inventory_allocations.build
    InventoryAllocationManager.new(pass_hold).save!(name: "Multi block", purpose: "sponsor", quantity: 2)
    pass_package = organization.sponsor_packages.create!(name: "Multi pkg", sponsor: package.sponsor,
      event: event, claim_deadline_at: 2.days.from_now.change(usec: 0))
    Sponsors::PackageManager.new(pass_package, actor: actor).link!(pass_hold)
    Sponsors::PackageManager.new(pass_package.reload, actor: actor).open!

    issued = Sponsors::CompIssuer.call(package: pass_package.reload, actor: actor,
      idempotency_key: "preserve-child-issue",
      recipients: [{ name: "Holder", email: "holder2@example.test", lines: [{ allocation_id: pass_hold.id, quantity: 1 }] }])
    root = issued.orders.sole.tickets.where(parent_ticket_id: nil).sole
    child_a = root.child_tickets.find_by!(event_id: night_a.id)
    child_b = root.child_tickets.find_by!(event_id: night_b.id)

    original_cancel_time = 2.hours.ago.change(usec: 0)
    child_b.update!(status: :cancelled, cancelled_at: original_cancel_time, cancellation_reason: "event_cancelled")
    child_b_scan_v = child_b.scan_credential_version
    child_b_display_v = child_b.display_credential_version

    described_class.call(package: pass_package.reload, ticket: root, actor: actor,
      idempotency_key: "preserve-child-correct", recipient: { name: "New", email: "new2@example.test" })

    child_b.reload
    expect(child_b).to be_cancelled
    expect(child_b.cancellation_reason).to eq("event_cancelled")
    expect(child_b.cancelled_at.change(usec: 0)).to eq(original_cancel_time)
    expect(child_b.scan_credential_version).to eq(child_b_scan_v + 1)
    expect(child_b.display_credential_version).to eq(child_b_display_v + 1)

    child_a.reload
    expect(child_a).to be_cancelled
    expect(child_a.cancellation_reason).to eq("comp_corrected")
    expect(root.reload.cancellation_reason).to eq("comp_corrected")
  end

  it "rotates display credentials on corrected tickets without affecting other tickets in the order" do
    recipients = [{
      name: "Guest A", email: "disp@example.test",
      lines: [{ allocation_id: hold.id, quantity: 2 }]
    }]
    order = Sponsors::CompIssuer.call(package: package.reload, actor: actor,
      idempotency_key: "display-cred-issue", recipients: recipients).orders.sole
    corrected_ticket, unaffected_ticket = order.tickets.where(parent_ticket_id: nil).order(:id).to_a

    old_display_token = TicketCredential.display(corrected_ticket)
    unaffected_display_token = TicketCredential.display(unaffected_ticket)
    old_version = corrected_ticket.display_credential_version
    unaffected_version = unaffected_ticket.display_credential_version

    correct!(corrected_ticket, key: "display-cred-correct")

    expect(corrected_ticket.reload.display_credential_version).to eq(old_version + 1)
    expect(TicketCredential.find_display(old_display_token)).to be_nil
    expect(unaffected_ticket.reload.display_credential_version).to eq(unaffected_version)
    expect(TicketCredential.find_display(unaffected_display_token)).to eq(unaffected_ticket)
  end
end

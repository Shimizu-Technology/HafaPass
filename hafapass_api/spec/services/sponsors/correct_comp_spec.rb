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

  it "counts ordinary free-ticket cancellation with reason 'comp_corrected' as returned before and after erasure, unlike real corrections" do
    orders = issue_comps!(2)
    corrected_root = orders.first.tickets.where(parent_ticket_id: nil).sole
    ordinary_root = orders.second.tickets.where(parent_ticket_id: nil).sole

    correct!(corrected_root, key: "sf1-real-correction")
    Commerce::FreeTicketCancellation.call(
      order: ordinary_root.order,
      tickets: [ordinary_root],
      actor: actor,
      reason: "comp_corrected",
      idempotency_key: "sf1-ordinary-cancel"
    )

    report = hold.reload.report
    expect(report[:issued_quantity]).to eq(2)
    expect(report[:returned_quantity]).to eq(1)
    expect(report[:net_issued_quantity]).to eq(1)
    expect(report[:corrected_quantity]).to eq(1)

    # Privacy erasure clears cancellation_reason on both cancelled tickets; counts must not drift.
    Ticket.where(id: [corrected_root.id, ordinary_root.id])
      .update_all(cancellation_reason: nil, holder_email: nil, attendee_email: nil, attendee_name: nil)

    erased_report = hold.reload.report
    expect(erased_report[:issued_quantity]).to eq(2)
    expect(erased_report[:returned_quantity]).to eq(1)
    expect(erased_report[:net_issued_quantity]).to eq(1)
    expect(erased_report[:corrected_quantity]).to eq(1)
  end

  it "rejects correction when the selling event is cancelled" do
    orders = issue_comps!(1)
    root = orders.sole.tickets.where(parent_ticket_id: nil).sole
    event.update!(status: :cancelled)

    expect {
      correct!(root, key: "cancelled-event")
    }.to raise_error(Sponsors::PackageManager::Invalid, /cancelled event/i)
  end

  it "rejects fresh correction after cancellation then archive while allowing committed replay" do
    orders = issue_comps!(2)
    committed_root = orders.first.tickets.where(parent_ticket_id: nil).sole
    surviving_root = orders.second.tickets.where(parent_ticket_id: nil).sole

    original = correct!(committed_root, key: "replay-archived-cancel")
    expect(original.replayed).to be false

    EventLifecycle.call(event: event, action: :cancel, actor: actor, reason: "Weather")
    event.event_cancellation_refund_run&.update!(status: :completed, completed_at: Time.current)
    Settlements::Finalizer.call(event: event.reload, actor: actor)
    EventLifecycle.call(event: event.reload, action: :archive, actor: actor)
    expect(event.reload).to be_archived
    expect(event).to be_cancelled_or_archived_from_cancelled

    expect {
      correct!(surviving_root, key: "fresh-archived-cancel")
    }.to raise_error(Sponsors::PackageManager::Invalid, /cancelled event/i)

    replayed = correct!(committed_root, key: "replay-archived-cancel")
    expect(replayed.replayed).to be true
    expect(replayed.correction.id).to eq(original.correction.id)
    expect(replayed.replacement_order.id).to eq(original.replacement_order.id)
  end

  it "counts a linked A -> B -> C correction chain as one slot under the live-pilot cap through real paid and comp entry points" do
    allow(Rails.env).to receive(:production?).and_return(true)
    allow(PlatformCapabilities).to receive(:enabled?).and_call_original
    gate_h_chain = create_live_money_proof_chain
    gate_h_submission = LiveMoneyProofReviews::Manager.submit!(
      organization: gate_h_chain[:organization], attributes: gate_h_chain[:attributes], actor: create(:user, :admin)
    )
    LiveMoneyProofReviews::Manager.approve!(submission: gate_h_submission, actor: create(:user, :admin))

    pilot_profile = gate_h_chain[:profile]
    pilot_org = gate_h_chain[:organization]
    pilot_actor = pilot_profile.user
    pilot_sponsor = pilot_org.sponsors.create!(name: "Pilot Sponsor")
    pilot_event = create(:event, :published, organizer_profile: pilot_profile, organization: pilot_org,
      starts_at: 1.day.from_now, ends_at: 1.day.from_now + 3.hours, max_capacity: 20, timezone: "Pacific/Guam")
    pilot_type = create(:ticket_type, event: pilot_event, name: "Pilot GA", price_cents: 2_500, quantity_available: 20)
    pilot_hold = pilot_type.inventory_allocations.build
    InventoryAllocationManager.new(pilot_hold).save!(name: "Pilot block", purpose: "sponsor", quantity: 4)
    pilot_package = pilot_org.sponsor_packages.create!(name: "Pilot package", sponsor: pilot_sponsor,
      event: pilot_event, claim_deadline_at: 2.days.from_now.change(usec: 0))
    Sponsors::PackageManager.new(pilot_package, actor: pilot_actor).link!(pilot_hold)
    Sponsors::PackageManager.new(pilot_package.reload, actor: pilot_actor).open!

    run = create_live_pilot_run(event: pilot_event, inventory_cap: 2).fetch(:run)

    # Issue root A (1 below cap of 2)
    issued = Sponsors::CompIssuer.call(package: pilot_package.reload, actor: pilot_actor,
      idempotency_key: "pilot-issue-a",
      recipients: [{ name: "Pilot Guest A", email: "pa@example.test", lines: [{ allocation_id: pilot_hold.id, quantity: 1 }] }]).orders
    ticket_a = issued.sole.tickets.where(parent_ticket_id: nil).sole
    expect(LivePilot.committed_ticket_quantity(pilot_event)).to eq(1)

    # Correct A -> B (still 1 unit committed)
    res_ab = described_class.call(package: pilot_package.reload, ticket: ticket_a, actor: pilot_actor,
      idempotency_key: "pilot-correct-ab", recipient: { name: "Pilot Guest B", email: "pb@example.test" })
    ticket_b = res_ab.replacement_order.tickets.where(parent_ticket_id: nil).sole
    expect(LivePilot.committed_ticket_quantity(pilot_event)).to eq(1)

    # Correct B -> C (linked chain still uses 1 unit committed)
    res_bc = described_class.call(package: pilot_package.reload, ticket: ticket_b, actor: pilot_actor,
      idempotency_key: "pilot-correct-bc", recipient: { name: "Pilot Guest C", email: "pc@example.test" })
    ticket_c = res_bc.replacement_order.tickets.where(parent_ticket_id: nil).sole
    expect(LivePilot.committed_ticket_quantity(pilot_event)).to eq(1)

    # Ordinary paid OrderCreator issuance succeeds when 1 below cap (reaches cap of 2)
    paid_result = Commerce::OrderCreator.call(
      event: pilot_event,
      line_items: [{ ticket_type_id: pilot_type.id, quantity: 1 }],
      buyer_email: "buyer1@example.test", buyer_name: "Buyer One",
      payment_required: false, service_fee: false, source: "box_office", payment_method: "door_cash",
      sold_by: pilot_actor
    )
    expect(paid_result.order).to be_persisted
    expect(paid_result.order.total_cents).to eq(2_500)
    expect(paid_result.order.payments.where(provider: "door_cash", status: :succeeded, amount_cents: 2_500)).to exist
    expect(LivePilot.committed_ticket_quantity(pilot_event)).to eq(2)

    # Ordinary paid issuance at cap is rejected by real OrderCreator entry point
    expect {
      Commerce::OrderCreator.call(
        event: pilot_event,
        line_items: [{ ticket_type_id: pilot_type.id, quantity: 1 }],
        buyer_email: "buyer2@example.test", buyer_name: "Buyer Two",
        payment_required: false, service_fee: false, source: "box_office", payment_method: "door_cash",
        sold_by: pilot_actor
      )
    }.to raise_error(LivePilot::InventoryLimitError)

    # Ordinary comp issuance at cap is also rejected through CompIssuer -> OrderCreator
    expect {
      Sponsors::CompIssuer.call(package: pilot_package.reload, actor: pilot_actor,
        idempotency_key: "pilot-issue-over-cap",
        recipients: [{ name: "Over Cap", email: "over@example.test", lines: [{ allocation_id: pilot_hold.id, quantity: 1 }] }])
    }.to raise_error(LivePilot::InventoryLimitError)

    # Correction of C -> D at cap succeeds and preserves committed count at cap
    res_cd = described_class.call(package: pilot_package.reload, ticket: ticket_c, actor: pilot_actor,
      idempotency_key: "pilot-correct-cd", recipient: { name: "Pilot Guest D", email: "pd@example.test" })
    expect(res_cd.replacement_order).to be_persisted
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

  it "preserves exact numbered family-pass slots at a full night and prevents sync from reviving cancelled slots" do
    pass_type = create(:ticket_type, event: event, name: "Family Pass", price_cents: 12_000,
      quantity_available: 10, is_pass: true, admissions_per_night: 2)
    night_a = create(:event, :published, organizer_profile: profile, organization: organization,
      starts_at: 1.day.from_now, ends_at: 1.day.from_now + 3.hours, max_capacity: 2)
    TicketTypeIncludedEvent.create!(ticket_type: pass_type, included_event: night_a)

    pass_hold = pass_type.inventory_allocations.build
    InventoryAllocationManager.new(pass_hold).save!(name: "Family block", purpose: "sponsor", quantity: 1)
    pass_package = organization.sponsor_packages.create!(name: "Family pkg", sponsor: package.sponsor,
      event: event, claim_deadline_at: 2.days.from_now.change(usec: 0))
    Sponsors::PackageManager.new(pass_package, actor: actor).link!(pass_hold)
    Sponsors::PackageManager.new(pass_package.reload, actor: actor).open!

    issued = Sponsors::CompIssuer.call(package: pass_package.reload, actor: actor,
      idempotency_key: "family-pass-issue",
      recipients: [{ name: "Family Holder", email: "family@example.test", lines: [{ allocation_id: pass_hold.id, quantity: 1 }] }])
    root = issued.orders.sole.tickets.where(parent_ticket_id: nil).sole
    child_1 = root.child_tickets.find_by!(event_id: night_a.id, pass_admission_number: 1)
    child_2 = root.child_tickets.find_by!(event_id: night_a.id, pass_admission_number: 2)

    cancelled_at = 1.hour.ago.change(usec: 0)
    child_1.update!(status: :cancelled, cancelled_at: cancelled_at, cancellation_reason: "guest_cancelled")
    expect(child_2.reload).to be_issued

    # Fill the remaining 1 spot on night_a so night_a is now at full capacity (2/2).
    filler_type = create(:ticket_type, :free, event: night_a, quantity_available: 1, quantity_sold: 1)
    filler_order = create(:order, :completed, event: night_a, total_cents: 0, subtotal_cents: 0,
      service_fee_cents: 0, discount_cents: 0)
    filler_item = create(:order_item, order: filler_order, ticket_type: filler_type, quantity: 1, unit_price_cents: 0)
    create(:ticket, order: filler_order, order_item: filler_item, ticket_type: filler_type, event: night_a)
    expect(EventCapacity.remaining_for(night_a)).to eq(0)

    result = described_class.call(package: pass_package.reload, ticket: root, actor: actor,
      idempotency_key: "family-pass-correct", recipient: { name: "New Family", email: "newfamily@example.test" })
    replacement_root = result.replacement_order.tickets.where(parent_ticket_id: nil).sole

    active_children = replacement_root.child_tickets.where(status: :issued)
    cancelled_children = replacement_root.child_tickets.where(status: :cancelled)
    expect(active_children.pluck(:event_id, :pass_admission_number)).to eq([[night_a.id, 2]])
    expect(cancelled_children.pluck(:event_id, :pass_admission_number)).to eq([[night_a.id, 1]])
    expect(cancelled_children.sole.cancellation_reason).to eq("guest_cancelled")
    expect(cancelled_children.sole.cancelled_at.change(usec: 0)).to eq(cancelled_at)
    expect(EventCapacity.remaining_for(night_a)).to eq(0)
    expect(night_a.tickets.where.not(status: :cancelled).count).to eq(2)

    # Running pass holder sync afterwards must NOT revive slot (night_a, 1)
    sync_result = Passes::SyncPassHolders.call(ticket_type: pass_type.reload, actor: actor)
    expect(sync_result.issued_ticket_count).to eq(0)
    expect(replacement_root.child_tickets.where(status: :issued).pluck(:event_id, :pass_admission_number))
      .to eq([[night_a.id, 2]])
    expect(EventCapacity.remaining_for(night_a)).to eq(0)
  end

  it "rejects correction for a pass with zero active nights (all cancelled or unsynced night only)" do
    pass_type = create(:ticket_type, event: event, name: "Empty Pass", price_cents: 10_000,
      quantity_available: 10, is_pass: true)
    night_a = create(:event, :published, organizer_profile: profile, organization: organization,
      starts_at: 1.day.from_now, ends_at: 1.day.from_now + 3.hours, max_capacity: 10)
    TicketTypeIncludedEvent.create!(ticket_type: pass_type, included_event: night_a)

    pass_hold = pass_type.inventory_allocations.build
    InventoryAllocationManager.new(pass_hold).save!(name: "Empty block", purpose: "sponsor", quantity: 1)
    pass_package = organization.sponsor_packages.create!(name: "Empty pkg", sponsor: package.sponsor,
      event: event, claim_deadline_at: 2.days.from_now.change(usec: 0))
    Sponsors::PackageManager.new(pass_package, actor: actor).link!(pass_hold)
    Sponsors::PackageManager.new(pass_package.reload, actor: actor).open!

    issued = Sponsors::CompIssuer.call(package: pass_package.reload, actor: actor,
      idempotency_key: "empty-pass-issue",
      recipients: [{ name: "Holder", email: "emptyholder@example.test", lines: [{ allocation_id: pass_hold.id, quantity: 1 }] }])
    root = issued.orders.sole.tickets.where(parent_ticket_id: nil).sole

    # Case (a): all included nights cancelled
    night_a.update!(status: :cancelled)
    root.child_tickets.update_all(status: :cancelled, cancelled_at: Time.current, cancellation_reason: "event_cancelled")
    expect {
      described_class.call(package: pass_package.reload, ticket: root.reload, actor: actor,
        idempotency_key: "empty-pass-correct-a", recipient: { name: "New", email: "newa@example.test" })
    }.to raise_error(Sponsors::PackageManager::Invalid, /no active nights/i)

    # Case (b): an unsynced eligible night B is added to the ticket type while original pass still has 0 active children
    night_b = create(:event, :published, organizer_profile: profile, organization: organization,
      starts_at: 2.days.from_now, ends_at: 2.days.from_now + 3.hours, max_capacity: 10)
    TicketTypeIncludedEvent.create!(ticket_type: pass_type, included_event: night_b)
    expect {
      described_class.call(package: pass_package.reload, ticket: root.reload, actor: actor,
        idempotency_key: "empty-pass-correct-b", recipient: { name: "New", email: "newb@example.test" })
    }.to raise_error(Sponsors::PackageManager::Invalid, /no active nights/i)
  end

  it "preserves exact archived-night family-pass slots across correction, unarchive, and sync without reviving cancelled slots" do
    pass_type = create(:ticket_type, event: event, name: "Archived Night Family Pass", price_cents: 12_000,
      quantity_available: 10, is_pass: true, admissions_per_night: 2)
    night_a = create(:event, :published, organizer_profile: profile, organization: organization,
      starts_at: 2.days.ago, ends_at: 2.days.ago + 3.hours, max_capacity: 2)
    night_b = create(:event, :published, organizer_profile: profile, organization: organization,
      starts_at: 2.days.from_now, ends_at: 2.days.from_now + 3.hours, max_capacity: 10)
    TicketTypeIncludedEvent.create!(ticket_type: pass_type, included_event: night_a)
    TicketTypeIncludedEvent.create!(ticket_type: pass_type, included_event: night_b)

    pass_hold = pass_type.inventory_allocations.build
    InventoryAllocationManager.new(pass_hold).save!(name: "Archived family block", purpose: "sponsor", quantity: 1)
    pass_package = organization.sponsor_packages.create!(name: "Archived family pkg", sponsor: package.sponsor,
      event: event, claim_deadline_at: 2.days.from_now.change(usec: 0))
    Sponsors::PackageManager.new(pass_package, actor: actor).link!(pass_hold)
    Sponsors::PackageManager.new(pass_package.reload, actor: actor).open!

    issued = Sponsors::CompIssuer.call(package: pass_package.reload, actor: actor,
      idempotency_key: "archived-family-issue",
      recipients: [{ name: "Original Family", email: "origfam@example.test", lines: [{ allocation_id: pass_hold.id, quantity: 1 }] }])
    root = issued.orders.sole.tickets.where(parent_ticket_id: nil).sole

    cancelled_at = 1.hour.ago.change(usec: 0)
    root.child_tickets.find_by!(event_id: night_a.id, pass_admission_number: 1)
      .update!(status: :cancelled, cancelled_at: cancelled_at, cancellation_reason: "guest_cancelled")
    expect(EventCapacity.remaining_for(night_a)).to eq(1)

    EventLifecycle.call(event: night_a, action: :complete, actor: actor)
    Settlements::Finalizer.call(event: night_a.reload, actor: actor)
    EventLifecycle.call(event: night_a.reload, action: :archive, actor: actor)
    expect(night_a.reload).to be_archived

    result = described_class.call(package: pass_package.reload, ticket: root.reload, actor: actor,
      idempotency_key: "archived-family-correct", recipient: { name: "New Family", email: "newfam@example.test" })
    replacement_root = result.replacement_order.tickets.where(parent_ticket_id: nil).sole

    night_a_active = replacement_root.child_tickets.where(event_id: night_a.id, status: :issued)
    night_a_cancelled = replacement_root.child_tickets.where(event_id: night_a.id, status: :cancelled)
    expect(night_a_active.pluck(:pass_admission_number)).to eq([2])
    expect(night_a_cancelled.pluck(:pass_admission_number)).to eq([1])
    expect(night_a_cancelled.sole.cancellation_reason).to eq("guest_cancelled")
    expect(night_a_cancelled.sole.cancelled_at.change(usec: 0)).to eq(cancelled_at)
    expect(night_a_cancelled.sole.scan_credential_version).to eq(2)
    expect(night_a_cancelled.sole.display_credential_version).to eq(2)
    expect(EventCapacity.remaining_for(night_a)).to eq(1)

    # Unarchive night_a (returns to completed, which is eligible_pass_night?) and run holder sync.
    EventLifecycle.call(event: night_a.reload, action: :unarchive, actor: actor, reason: "Reopen audit")
    expect(night_a.reload).to be_completed
    sync_result = Passes::SyncPassHolders.call(ticket_type: pass_type.reload, actor: actor)
    expect(sync_result.issued_ticket_count).to eq(0)

    expect(replacement_root.child_tickets.where(event_id: night_a.id, status: :issued).pluck(:pass_admission_number)).to eq([2])
    expect(replacement_root.child_tickets.where(event_id: night_a.id, status: :cancelled).pluck(:pass_admission_number)).to eq([1])
    expect(EventCapacity.remaining_for(night_a)).to eq(1)
  end

  it "clears the parent organizer waiver status to signed once the remaining active admission signs on a corrected family pass" do
    waiver = create(:event_waiver, event: event, title: "Pass Liability Waiver", version: "1.0", required: true, active: true)
    pass_type = create(:ticket_type, event: event, name: "Waiver Family Pass", price_cents: 12_000,
      quantity_available: 10, is_pass: true, admissions_per_night: 2)
    night_a = create(:event, :published, organizer_profile: profile, organization: organization,
      starts_at: 1.day.from_now, ends_at: 1.day.from_now + 3.hours, max_capacity: 10)
    TicketTypeIncludedEvent.create!(ticket_type: pass_type, included_event: night_a)

    pass_hold = pass_type.inventory_allocations.build
    InventoryAllocationManager.new(pass_hold).save!(name: "Waiver family block", purpose: "sponsor", quantity: 1)
    pass_package = organization.sponsor_packages.create!(name: "Waiver family pkg", sponsor: package.sponsor,
      event: event, claim_deadline_at: 2.days.from_now.change(usec: 0))
    Sponsors::PackageManager.new(pass_package, actor: actor).link!(pass_hold)
    Sponsors::PackageManager.new(pass_package.reload, actor: actor).open!

    issued = Sponsors::CompIssuer.call(package: pass_package.reload, actor: actor,
      idempotency_key: "waiver-family-issue",
      recipients: [{ name: "Waiver Orig", email: "waiverorig@example.test", lines: [{ allocation_id: pass_hold.id, quantity: 1 }] }])
    root = issued.orders.sole.tickets.where(parent_ticket_id: nil).sole
    root.child_tickets.find_by!(event_id: night_a.id, pass_admission_number: 1)
      .update!(status: :cancelled, cancelled_at: 1.hour.ago, cancellation_reason: "guest_cancelled")

    result = described_class.call(package: pass_package.reload, ticket: root.reload, actor: actor,
      idempotency_key: "waiver-family-correct", recipient: { name: "Waiver New", email: "waivernew@example.test" })
    replacement_root = result.replacement_order.tickets.where(parent_ticket_id: nil).sole

    expect(replacement_root.waiver_signing_links.pluck(:pass_admission_number)).to eq([2])
    before_status = Waivers::TicketStatus.for(replacement_root, include_active_link: true)
    expect(before_status.waiver_required?).to be true
    expect(before_status.waiver_signed?).to be false
    expect(before_status.status).to eq("pending")
    expect(before_status.active_link&.pass_admission_number).to eq(2)

    WaiverAcceptance.create!(
      order: replacement_root.order,
      ticket: replacement_root,
      event_waiver: waiver,
      version: waiver.version,
      content_digest: waiver.content_digest,
      holder_generation: replacement_root.waiver_generation,
      pass_admission_number: 2,
      accepted_at: Time.current,
      participant_name: "Waiver New",
      signed_name: "Waiver New",
      signing_method: "sign_later_link",
      ip_address: "198.51.100.10",
      user_agent: "RSpec"
    )

    after_status = Waivers::TicketStatus.for(replacement_root.reload, include_active_link: true)
    expect(after_status.waiver_required?).to be true
    expect(after_status.waiver_signed?).to be true
    expect(after_status.status).to eq("signed")
    expect(after_status.pending_waivers).to be_empty
    expect(after_status.active_link).to be_nil
  end

  it "aligns waiver applicability, link issuance, and parent rollup across crossed archived-night slots" do
    pass_type = create(:ticket_type, event: event, name: "Crossed Slot Family Pass", price_cents: 12_000,
      quantity_available: 10, is_pass: true, admissions_per_night: 2)
    night_a = create(:event, :published, organizer_profile: profile, organization: organization,
      starts_at: 2.days.ago, ends_at: 2.days.ago + 3.hours, max_capacity: 10)
    night_b = create(:event, :published, organizer_profile: profile, organization: organization,
      starts_at: 2.days.from_now, ends_at: 2.days.from_now + 3.hours, max_capacity: 10)
    night_a_waiver = create(:event_waiver, event: night_a, title: "Night A Liability Waiver", version: "1.0",
      required: true, active: true)
    TicketTypeIncludedEvent.create!(ticket_type: pass_type, included_event: night_a)
    TicketTypeIncludedEvent.create!(ticket_type: pass_type, included_event: night_b)

    pass_hold = pass_type.inventory_allocations.build
    InventoryAllocationManager.new(pass_hold).save!(name: "Crossed slot family block", purpose: "sponsor", quantity: 1)
    pass_package = organization.sponsor_packages.create!(name: "Crossed slot pkg", sponsor: package.sponsor,
      event: event, claim_deadline_at: 2.days.from_now.change(usec: 0))
    Sponsors::PackageManager.new(pass_package, actor: actor).link!(pass_hold)
    Sponsors::PackageManager.new(pass_package.reload, actor: actor).open!

    issued = Sponsors::CompIssuer.call(package: pass_package.reload, actor: actor,
      idempotency_key: "crossed-slot-issue",
      recipients: [{ name: "Crossed Orig", email: "crossedorig@example.test", lines: [{ allocation_id: pass_hold.id, quantity: 1 }] }])
    root = issued.orders.sole.tickets.where(parent_ticket_id: nil).sole

    # Admission #1 survives only on archived night_a; admission #2 survives only on active night_b.
    root.child_tickets.find_by!(event_id: night_a.id, pass_admission_number: 2)
      .update!(status: :cancelled, cancelled_at: 1.hour.ago, cancellation_reason: "guest_cancelled")
    root.child_tickets.find_by!(event_id: night_b.id, pass_admission_number: 1)
      .update!(status: :cancelled, cancelled_at: 1.hour.ago, cancellation_reason: "guest_cancelled")

    EventLifecycle.call(event: night_a, action: :complete, actor: actor)
    Settlements::Finalizer.call(event: night_a.reload, actor: actor)
    EventLifecycle.call(event: night_a.reload, action: :archive, actor: actor)
    expect(night_a.reload).to be_archived

    result = described_class.call(package: pass_package.reload, ticket: root.reload, actor: actor,
      idempotency_key: "crossed-slot-correct", recipient: { name: "Crossed New", email: "crossednew@example.test" })
    replacement_root = result.replacement_order.tickets.where(parent_ticket_id: nil).sole

    expect(replacement_root.waiver_signing_links.order(:pass_admission_number).pluck(:pass_admission_number)).to eq([1, 2])

    initial_status = Waivers::TicketStatus.for(replacement_root, include_active_link: true)
    expect(initial_status.waiver_required?).to be true
    expect(initial_status.waiver_signed?).to be false
    expect(initial_status.status).to eq("pending")
    expect(initial_status.pending_waivers).to eq([night_a_waiver])
    expect(initial_status.active_link&.pass_admission_number).to eq(1)

    WaiverAcceptance.create!(
      order: replacement_root.order,
      ticket: replacement_root,
      event_waiver: night_a_waiver,
      version: night_a_waiver.version,
      content_digest: night_a_waiver.content_digest,
      holder_generation: replacement_root.waiver_generation,
      pass_admission_number: 2,
      accepted_at: Time.current,
      participant_name: "Crossed New #2",
      signed_name: "Crossed New #2",
      signing_method: "sign_later_link",
      ip_address: "198.51.100.10",
      user_agent: "RSpec"
    )

    partial_status = Waivers::TicketStatus.for(replacement_root.reload, include_active_link: true)
    expect(partial_status.waiver_required?).to be true
    expect(partial_status.waiver_signed?).to be false
    expect(partial_status.status).to eq("pending")
    expect(partial_status.active_link&.pass_admission_number).to eq(1)

    WaiverAcceptance.create!(
      order: replacement_root.order,
      ticket: replacement_root,
      event_waiver: night_a_waiver,
      version: night_a_waiver.version,
      content_digest: night_a_waiver.content_digest,
      holder_generation: replacement_root.waiver_generation,
      pass_admission_number: 1,
      accepted_at: Time.current,
      participant_name: "Crossed New #1",
      signed_name: "Crossed New #1",
      signing_method: "sign_later_link",
      ip_address: "198.51.100.10",
      user_agent: "RSpec"
    )

    final_status = Waivers::TicketStatus.for(replacement_root.reload, include_active_link: true)
    expect(final_status.waiver_required?).to be true
    expect(final_status.waiver_signed?).to be true
    expect(final_status.status).to eq("signed")
    expect(final_status.pending_waivers).to be_empty
    expect(final_status.active_link).to be_nil
  end
end

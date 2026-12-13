# frozen_string_literal: true

require "rails_helper"

RSpec.describe Admissions::ManifestBuilder do
  include ActiveSupport::Testing::TimeHelpers

  let(:profile) { create(:organizer_profile) }
  let(:event) { create(:event, :published, organizer_profile: profile) }
  let(:ticket_type) { create(:ticket_type, event: event) }
  let(:order) { create(:order, event: event, buyer_email: "door@example.com", buyer_name: "Door Guest") }
  let!(:ticket) { create(:ticket, event: event, order: order, ticket_type: ticket_type) }

  it "matches browser JSON.stringify bytes for schema scalars, controls, and Unicode" do
    value = { "z" => ["A\tB\nC\r\"\\", nil, true, false, 17],
      "event" => { "title" => "Music & Food <show> 🎟️ José\u2028", "id" => 9 } }
    # SHA-256 of the recursively sorted JSON.stringify representation, independently
    # generated in Node. Rails HTML escaping must not alter signed protocol bytes.
    expect(Digest::SHA256.hexdigest(described_class.canonical_json(value)))
      .to eq("75f44dd8bb67cc39d30cd34741caa6a9867b0b01a28cc3e764922ad59d485d4a")
  end

  it "builds a reusable signed manifest with only door-safe attendee data" do
    manifest = described_class.call(event: event, actor: profile.user)

    expect(manifest).to have_attributes(version: 1, ticket_count: 1, algorithm: "PS256")
    expect(manifest.payload["schema_version"]).to eq(2)
    expect(Admissions::ManifestSigner.verify(digest: manifest.digest, signature: manifest.signature)).to be(true)
    expect(Digest::SHA256.hexdigest(described_class.canonical_json(manifest.payload))).to eq(manifest.digest)
    expect(manifest.payload.dig("tickets", 0)).to include(
      "ticket_id" => ticket.id,
      "attendee_name" => "Door Guest",
      "ticket_type" => "General Admission",
      "ticket_type_name" => "General Admission",
      "door_check_mode" => "instant",
      "door_alert_label" => nil,
      "door_instructions" => nil,
      "door_fields" => [],
      "state" => "valid"
    )
    expect(manifest.payload.to_json).not_to include("door@example.com", ticket.scan_credential)
    expect(described_class.call(event: event, actor: profile.user)).to eq(manifest)
  end

  [nil, ""].each do |timezone|
    it "preserves the Guam service day in historical evidence with timezone #{timezone.inspect}" do
      scan_at = Time.utc(2027, 4, 19, 0, 0)
      event.update_columns(starts_at: scan_at - 1.day, ends_at: scan_at + 1.day, timezone: timezone)
      travel_to(scan_at) do
        manifest = described_class.call(event: event, actor: profile.user)

        expect(manifest.payload.dig("event", "service_day")).to eq("2027-04-19")
        expect(Admissions::IdEvidence.historical_service_day(manifest, scan_at)).to eq(Date.new(2027, 4, 19))
      end
    end
  end

  it "refuses to issue a manifest when the admission window ends during the build" do
    window_end = (event.ends_at || event.starts_at) + described_class::EVENT_GRACE
    travel_to(window_end - 1.second)
    builder = described_class.new(event: event, actor: profile.user)
    allow(builder).to receive(:manifest_tickets).and_wrap_original do |load_tickets|
      tickets = load_tickets.call
      travel_to(window_end + 1.second)
      tickets
    end

    expect { builder.call }.to raise_error(described_class::ManifestError, "The event admission window has ended")
    expect(event.admission_manifests.reload).to be_empty
  ensure
    travel_back
  end

  it "signs only opted-in answers and minimizes buyer data, even in a mixed cart" do
    ticket.update!(attendee_name: "Maria Cruz")
    other_type = create(:ticket_type, event: event)
    other_ticket = create(:ticket, event: event, order: order, ticket_type: other_type, attendee_name: "Jesse")
    create_answer("Order choices", %w[Maroon Gold], kind: :multi_select, options: %w[Maroon Gold], position: 0)
    create_answer("Graduation Year", 1998, ticket: ticket, kind: :number, position: 4)
    create_answer("Earlier field", "翠" * 100, ticket: ticket, position: 3)
    create_answer("Tied position", true, ticket: ticket, kind: :checkbox, position: 3)
    create_answer("Unchecked", false, kind: :checkbox)
    create_answer("Blank", "   ")
    create_answer("Private phone", "sensitive", show_on_scanner: false)
    create_answer("Other ticket", "other attendee only", ticket: other_ticket)
    create_answer("Other type", "other type only", ticket_type_ids: [other_type.id])

    manifest = described_class.call(event: event, actor: profile.user)
    entry = manifest.payload.fetch("tickets").find { |item| item["ticket_id"] == ticket.id }
    expect(entry).to include("attendee_name" => "Maria Cruz", "door_fields" => [
      { "label" => "Earlier field", "value" => "#{'翠' * 79}…" },
      { "label" => "Tied position", "value" => "Yes" },
      { "label" => "Graduation Year", "value" => "1998" },
      { "label" => "Order choices", "value" => "Maroon, Gold" }
    ])
    expect(entry).not_to have_key("buyer_name")
    expect(manifest.payload.to_json).not_to include("sensitive", "Door Guest")

    ticket_type.update!(scanner_show_buyer: true, door_check_mode: "verify", door_alert_label: "CHECK ID",
      door_instructions: "Confirm graduation year")
    updated = described_class.call(event: event, actor: profile.user)
    expect(updated.version).to eq(manifest.version + 1)
    expect(updated.payload.fetch("tickets").first).to include(
      "buyer_name" => "Door Guest", "door_check_mode" => "verify", "door_alert_label" => "CHECK ID",
      "door_instructions" => "Confirm graduation year"
    )
    expect(Admissions::ManifestSigner.verify(digest: updated.digest, signature: updated.signature)).to be(true)
    ticket.update!(attendee_name: " door guest ")
    same_person = described_class.call(event: event, actor: profile.user).payload.fetch("tickets").first
    expect(same_person).not_to have_key("buyer_name")
    ticket.update!(attendee_name: " ")
    blank_attendee = described_class.call(event: event, actor: profile.user).payload.fetch("tickets").first
    expect(blank_attendee).to include("attendee_name" => "Guest")
  end

  def build_sponsor_allocation(org:, event:, ticket_type:, sponsor_name:)
    slug = sponsor_name.downcase.gsub(/\s+/, "")
    sponsor = Sponsor.create!(organization: org, name: sponsor_name,
      contact_email: "contact@#{slug}.example.com", contact_phone: "+16715550199")
    package = SponsorPackage.create!(
      organization: org, sponsor: sponsor, event: event,
      name: "#{sponsor_name} Package", state: :open, claim_deadline_at: 1.week.from_now
    )
    allocation = InventoryAllocation.create!(
      ticket_type: ticket_type, name: "#{sponsor_name} Comps", purpose: "sponsor",
      quantity: 10, sponsor_package: package
    )
    SponsorPackageLine.create!(
      sponsor_package: package, event: event, ticket_type: ticket_type, inventory_allocation: allocation
    )
    allocation
  end

  it "signs the sponsor_comp_label for a direct sponsor comp ticket and refreshes when the sponsor name changes" do
    allocation = build_sponsor_allocation(org: profile.organization, event: event,
      ticket_type: ticket_type, sponsor_name: "Big Co")
    ticket.update!(inventory_allocation: allocation)

    manifest = described_class.call(event: event, actor: profile.user)
    entry = manifest.payload.dig("tickets", 0)
    expect(entry["sponsor_comp_label"]).to eq("Sponsor comp · Big Co")
    expect(manifest.payload.to_json).not_to include("@bigco.example.com")
    expect(manifest.payload.to_json).not_to include("+16715550199")

    allocation.sponsor_package.sponsor.update!(name: "New Co")
    refreshed = described_class.call(event: event, actor: profile.user)
    expect(refreshed.version).to eq(manifest.version + 1)
    expect(refreshed.payload.dig("tickets", 0, "sponsor_comp_label")).to eq("Sponsor comp · New Co")
  end

  it "signs the sponsor_comp_label for a pass child whose parent holds the allocation" do
    pass_type = create(:ticket_type, event: event, is_pass: true, quantity_available: 10)
    allocation = build_sponsor_allocation(org: profile.organization, event: event,
      ticket_type: pass_type, sponsor_name: "Pass Sponsor")
    pass_order = create(:order, event: event)
    parent = create(:ticket, event: event, order: pass_order, ticket_type: pass_type,
      inventory_allocation: allocation)
    child = create(:ticket, event: event, order: pass_order, ticket_type: ticket_type,
      parent_ticket: parent, inventory_allocation: nil)

    manifest = described_class.call(event: event, actor: profile.user)
    child_entry = manifest.payload.fetch("tickets").find { |e| e["ticket_id"] == child.id }
    expect(child_entry).not_to be_nil
    expect(child_entry["sponsor_comp_label"]).to eq("Sponsor comp · Pass Sponsor")
  end

  it "omits sponsor_comp_label for tickets without a linked sponsor allocation" do
    manifest = described_class.call(event: event, actor: profile.user)
    expect(manifest.payload.dig("tickets", 0)).not_to have_key("sponsor_comp_label")
  end

  it "exposes no sponsor PII in the signed manifest" do
    sponsor = Sponsor.create!(organization: profile.organization, name: "Safe Corp",
      contact_email: "ceo@safecorp.example.com", contact_phone: "+16715559999")
    package = SponsorPackage.create!(organization: profile.organization, sponsor: sponsor,
      event: event, name: "Safe Pkg", state: :open, claim_deadline_at: 1.week.from_now)
    allocation = InventoryAllocation.create!(ticket_type: ticket_type, name: "Safe Comps",
      purpose: "sponsor", quantity: 5, sponsor_package: package)
    SponsorPackageLine.create!(sponsor_package: package, event: event,
      ticket_type: ticket_type, inventory_allocation: allocation)
    ticket.update!(inventory_allocation: allocation)

    manifest = described_class.call(event: event, actor: profile.user)
    json = manifest.payload.to_json
    expect(json).not_to include("ceo@safecorp.example.com")
    expect(json).not_to include("+16715559999")
  end

  def create_answer(prompt, value, ticket: nil, **settings)
    question = create(:registration_question, **{ event: event, prompt: prompt, show_on_scanner: true,
      scope: ticket ? :ticket : :order }.merge(settings))
    order.registration_responses.create!(registration_question: question, ticket: ticket,
      prompt_snapshot: prompt, kind_snapshot: RegistrationQuestion.kinds.fetch(question.kind),
      options_snapshot: question.options, answered_at: Time.current, answer: { "value" => value })
  end

  it "signs a new refund-blocked version and restores eligibility only after a definitive failure" do
    original = described_class.call(event: event, actor: profile.user)
    refund = create(:refund, order: order, status: :pending, provider_refund_id: nil, succeeded_at: nil,
      failure_code: "provider_result_unknown")
    refund.refund_tickets.create!(ticket: ticket, amount_cents: refund.amount_cents)

    blocked = described_class.call(event: event, actor: profile.user)
    expect(blocked.version).to eq(original.version + 1)
    expect(blocked.payload.dig("tickets", 0, "state")).to eq("refund_pending")
    expect(Admissions::ManifestSigner.verify(digest: blocked.digest, signature: blocked.signature)).to be(true)
    expect(original.reload.payload.dig("tickets", 0, "state")).to eq("valid")
    expect(ticket.reload).not_to be_admission_allowed

    Commerce::RefundCreator.reconcile_refund!(refund: refund,
      provider_refund: OpenStruct.new(id: "re_synthetic_failed", status: "failed"))
    renewed = described_class.call(event: event, actor: profile.user)
    expect(renewed.version).to eq(blocked.version + 1)
    expect(renewed.payload.dig("tickets", 0, "state")).to eq("valid")
    expect(refund.reload).to be_failed
    expect(ticket.reload).to be_admission_allowed
  end

  it "creates a new immutable version when a ticket credential or state changes" do
    original = described_class.call(event: event, actor: profile.user)
    ticket.rotate_scan_credential!
    revised = described_class.call(event: event, actor: profile.user)

    expect(revised.version).to eq(2)
    expect(revised.digest).not_to eq(original.digest)
    expect { original.update!(ticket_count: 99) }.to raise_error(ActiveRecord::ReadonlyAttributeError)
    expect(original.reload.ticket_count).to eq(1)
  end

  # Offline scanners refuse a code in red only when the signed list says why.
  # A code missing from the list may be a newer sale, so it is held in amber.
  it "keeps cancelled, transferred and used tickets on the signed list with their reasons" do
    cancelled = create(:ticket, :cancelled, event: event, order: order, ticket_type: ticket_type, attendee_name: "Cancelled Guest")
    transferred = create(:ticket, :transferred, event: event, order: order, ticket_type: ticket_type, attendee_name: "Old Holder")
    used = create(:ticket, :checked_in, event: event, order: order, ticket_type: ticket_type, attendee_name: "Inside Guest")

    manifest = described_class.call(event: event, actor: profile.user)
    states = manifest.payload.fetch("tickets").to_h { |entry| [entry["ticket_id"], entry.slice("state", "attendee_name")] }

    expect(states).to include(
      ticket.id => { "state" => "valid", "attendee_name" => "Door Guest" },
      cancelled.id => { "state" => "cancelled", "attendee_name" => "Cancelled Guest" },
      transferred.id => { "state" => "transferred", "attendee_name" => "Old Holder" },
      used.id => { "state" => "admitted", "attendee_name" => "Inside Guest" }
    )
    used_entry = manifest.payload.fetch("tickets").find { |entry| entry["ticket_id"] == used.id }
    expected_prior_at = (used.last_entry_at || used.checked_in_at).iso8601(6)
    expect(used_entry).to include("checked_in_at" => expected_prior_at, "last_entry_at" => expected_prior_at)
    valid_entry = manifest.payload.fetch("tickets").find { |entry| entry["ticket_id"] == ticket.id }
    expect(valid_entry).not_to have_key("checked_in_at")
    expect(valid_entry).not_to have_key("last_entry_at")
    expect(Admissions::ManifestSigner.verify(digest: manifest.digest, signature: manifest.signature)).to be(true)
    expect(manifest.payload.to_json).not_to include("door@example.com")
  end

  # Every cancellation, refund, transfer and buyer rotation replaces the scan
  # credential. The old screenshot must still be refused offline in red.
  it "signs recent replaced credentials so an offline phone refuses old codes" do
    free_order = create(:order, event: event, total_cents: 0, subtotal_cents: 0, service_fee_cents: 0, buyer_name: "Free Guest")
    cancelled = create(:ticket, event: event, order: free_order, ticket_type: ticket_type)
    transferred = create(:ticket, event: event, order: create(:order, event: event), ticket_type: ticket_type)
    old_codes = [ticket, cancelled, transferred].to_h { |item| [item.id, Digest::SHA256.hexdigest(item.scan_credential)] }

    ticket.rotate_scan_credential!
    Commerce::FreeTicketCancellation.call(order: free_order, tickets: [cancelled], actor: profile.user,
      reason: "organizer_free_ticket_cancellation", idempotency_key: "spec-cancel")
    recipient = create(:user)
    allow(ClerkIdentity).to receive(:email_matches?).with(user: recipient, email: recipient.email).and_return(true)
    transfer = create(:ticket_transfer, ticket: transferred, recipient_email: recipient.email)
    TicketTransfers::Manager.accept!(token: TicketTransferCredential.issue(transfer), user: recipient)

    manifest = described_class.call(event: event, actor: profile.user)
    entries = manifest.payload.fetch("tickets").index_by { |entry| entry["ticket_id"] }
    expect(Admissions::ManifestSigner.verify(digest: manifest.digest, signature: manifest.signature)).to be(true)
    expect(Digest::SHA256.hexdigest(described_class.canonical_json(manifest.payload))).to eq(manifest.digest)

    [ticket, cancelled, transferred].each do |item|
      entry = entries.fetch(item.id)
      expect(item.reload.scan_credential_version).to eq(2)
      expect(entry["credential_hash"]).to eq(Digest::SHA256.hexdigest(item.scan_credential))
      expect(entry["prior_credential_hashes"]).to eq([old_codes.fetch(item.id)])
      # An old code never matches the current credential, so it can never admit.
      expect(entry["credential_hash"]).not_to eq(old_codes.fetch(item.id))
    end
    expect(entries.fetch(cancelled.id)["state"]).to eq("cancelled")
    expect(entries.fetch(transferred.id)["state"]).to eq("valid")
    expect(entries.fetch(ticket.id)["state"]).to eq("valid")
    untouched = create(:ticket, event: event, order: order, ticket_type: ticket_type)
    expect(described_class.call(event: event, actor: profile.user).payload.fetch("tickets")
      .find { |entry| entry["ticket_id"] == untouched.id }).not_to have_key("prior_credential_hashes")
  end

  it "bounds replaced credentials to the most recent versions" do
    6.times { ticket.rotate_scan_credential! }
    entry = described_class.call(event: event, actor: profile.user).payload.dig("tickets", 0)

    expect(ticket.reload.scan_credential_version).to eq(7)
    expect(entry["prior_credential_hashes"]).to eq([6, 5, 4, 3].map do |version|
      Digest::SHA256.hexdigest(TicketCredential.scan(ticket, version: version))
    end)
  end

  it "signs the aggregate pending-full fence for legacy amount-only rows and clears only a definitive failure" do
    original = described_class.call(event: event, actor: profile.user)
    refund = create(:refund, order: order, amount_cents: order.total_cents, status: :pending,
      provider_refund_id: nil, succeeded_at: nil, failure_code: "provider_result_unknown")
    expect(refund.refund_tickets).to be_empty
    paused = described_class.call(event: event, actor: profile.user)
    expect(paused.version).to eq(original.version + 1)
    expect(paused.payload.dig("tickets", 0, "state")).to eq("refund_pending")
    expect(Admissions::ManifestSigner.verify(digest: paused.digest, signature: paused.signature)).to be(true)
    expect(original.reload.payload.dig("tickets", 0, "state")).to eq("valid")

    Commerce::RefundCreator.reconcile_refund!(refund: refund,
      provider_refund: OpenStruct.new(id: "re_synthetic_full_failed", status: "failed"))
    resumed = described_class.call(event: event, actor: profile.user)
    expect(resumed.version).to eq(paused.version + 1)
    expect(resumed.payload.dig("tickets", 0, "state")).to eq("valid")
  end

  it "does not make retained inventory valid when an exception is resolved and a used ticket is reversed" do
    ticket.check_in!
    refund = create(:refund, order: order)
    retention = Commerce::FinancialReversalInventory.call(ticket: ticket, refund: refund)
    retained = described_class.call(event: event, actor: profile.user)
    expect(retained.payload.dig("tickets", 0, "state")).to eq("inventory_retained")
    retention.reconciliation_exception.resolve!
    ticket.reverse_check_in!
    refreshed = described_class.call(event: event, actor: profile.user)
    expect(refreshed.payload.dig("tickets", 0, "state")).to eq("inventory_retained")
    expect(ticket.reload).not_to be_admission_allowed
  end

  it "signs exact accepted reversal proofs across independent staff and manager devices" do
    staff = create(:user)
    create(:organization_membership, organization: profile.organization, user: staff, role: :scanner)
    create(:event_staff_assignment, organization: profile.organization, event: event, user: staff, role: :scanner)
    staff_device = create(:scanner_device, organization: profile.organization, event: event, user: staff)
    manager_device = create(:scanner_device, organization: profile.organization, event: event, user: profile.user)
    prepared = described_class.call(event: event, actor: staff)
    scan = { action_uuid: "staff-first", kind: "admit", source: "online", sequence: 1,
      manifest_version: prepared.version, occurred_at: Time.current.iso8601(6), ticket_id: ticket.id,
      credential_hash: Digest::SHA256.hexdigest(ticket.scan_credential) }
    admitted = Admissions::Reconciler.call(device: staff_device, actor: staff, actions: [scan]).first.action
    admitted_manifest = described_class.call(event: event, actor: staff)
    expect(admitted_manifest.payload.dig("tickets", 0, "state")).to eq("admitted")
    undo = { action_uuid: "manager-first-undo", kind: "reverse", source: "online", sequence: 1,
      manifest_version: admitted_manifest.version, occurred_at: Time.current.iso8601(6), reverses_action_uuid: admitted.action_uuid }
    reversed = Admissions::Reconciler.call(device: manager_device, actor: profile.user, actions: [undo]).first.action
    repeated = Admissions::Reconciler.call(device: manager_device, actor: profile.user,
      actions: [undo.merge(action_uuid: "manager-repeat-undo", sequence: 2)]).first.action
    expect(reversed).to be_result_accepted
    expect(repeated).to be_result_conflict
    expect(ticket.reload).to be_issued
    refreshed = described_class.call(event: event, actor: staff)
    expect(refreshed.payload.dig("tickets", 0)).to include("state" => "valid",
      "reversed_admission_action_uuids" => [admitted.action_uuid])
    expect(Admissions::ManifestSigner.verify(digest: refreshed.digest, signature: refreshed.signature)).to be(true)

    later = Admissions::Reconciler.call(device: staff_device, actor: staff,
      actions: [scan.merge(action_uuid: "staff-later", sequence: 2, manifest_version: refreshed.version,
        occurred_at: Time.current.iso8601(6))]).first.action
    expect(later).to be_result_accepted
    later_manifest = described_class.call(event: event, actor: staff)
    expect(later_manifest.payload.dig("tickets", 0)).to include("state" => "admitted",
      "reversed_admission_action_uuids" => [admitted.action_uuid])
    stale_undo = Admissions::Reconciler.call(device: manager_device, actor: profile.user,
      actions: [undo.merge(action_uuid: "manager-stale-first-undo", sequence: 3)]).first.action
    expect(stale_undo).to be_result_conflict
    expect(stale_undo.reason_code).to eq("already_reversed")
    expect(ticket.reload).to be_checked_in
    Admissions::Reconciler.call(device: manager_device, actor: profile.user,
      actions: [undo.merge(action_uuid: "manager-later-undo", sequence: 4, reverses_action_uuid: later.action_uuid)]).first
    final_manifest = described_class.call(event: event, actor: staff)
    expect(final_manifest.payload.dig("tickets", 0)).to include("state" => "valid",
      "reversed_admission_action_uuids" => [admitted.action_uuid, later.action_uuid].sort)
    expect(described_class.call(event: event, actor: staff)).to eq(final_manifest)
  end
end

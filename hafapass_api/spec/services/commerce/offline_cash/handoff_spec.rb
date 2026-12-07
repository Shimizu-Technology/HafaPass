# frozen_string_literal: true

require "rails_helper"

RSpec.describe Commerce::OfflineCash::Handoff do
  let(:organizer) { create(:organizer_profile) }
  let(:organization) { organizer.organization }
  let(:event) do
    create(:event, :published, organizer_profile: organizer,
      starts_at: 1.hour.ago, ends_at: 4.hours.from_now, max_capacity: 20,
      box_office_locations: [{ "name" => "Door", "admits_at_door" => true }])
  end
  let(:ticket_type) { create(:ticket_type, event: event, quantity_available: 10, price_cents: 2000) }
  let(:hold) do
    hold = ticket_type.inventory_allocations.build
    InventoryAllocationManager.new(hold).save!(name: "Door", purpose: "box_office",
      sales_location: "Door", quantity: 5)
    hold
  end
  let(:seller) { organizer.user }
  let(:device_id) { SecureRandom.uuid }
  let(:pack) do
    hold
    Commerce::OfflineCash::PackManager.issue!(event: event, seller: seller, device_id: device_id,
      location: "Door", line_items: [{ ticket_type_id: ticket_type.id, quantity: 2 }])
  end
  let(:digest) { "a" * 64 }

  it "stamps handoff_confirmed_at with the digest and bounded entries" do
    result = described_class.call(pack: pack, actor: seller, device_id: device_id,
      journal_digest: digest, journal_entries: ["entry-1", "entry-2"])

    pack.reload
    expect(result.replayed).to be(false)
    expect(pack.handoff_confirmed_at).to be_present
    expect(pack.handoff_journal_digest).to eq(digest)
    expect(pack.handoff_journal_entries).to eq(["entry-1", "entry-2"])
    expect(pack.closed_at).to be_present
  end

  it "returns the prior acknowledgement on an identical replay without re-releasing stock" do
    described_class.call(pack: pack, actor: seller, device_id: device_id,
      journal_digest: digest, journal_entries: [])

    replay = described_class.call(pack: pack.reload, actor: seller, device_id: device_id,
      journal_digest: digest, journal_entries: [])

    expect(replay.replayed).to be(true)
    expect(pack.reload.handoff_journal_digest).to eq(digest)
    allocation = hold.reload
    expect(allocation.offline_reserved_quantity).to eq(0)
  end

  it "rejects a replay with a changed digest" do
    described_class.call(pack: pack, actor: seller, device_id: device_id,
      journal_digest: digest, journal_entries: [])

    expect do
      described_class.call(pack: pack.reload, actor: seller, device_id: device_id,
        journal_digest: "b" * 64, journal_entries: [])
    end.to raise_error(Commerce::OfflineCash::Conflict)
  end

  it "refuses a request from a different device even with the same pack id" do
    expect do
      described_class.call(pack: pack, actor: seller, device_id: SecureRandom.uuid,
        journal_digest: digest, journal_entries: [])
    end.to raise_error(Commerce::OfflineCash::WrongDevice)
  end

  it "rejects malformed digest shapes" do
    expect do
      described_class.call(pack: pack, actor: seller, device_id: device_id,
        journal_digest: "not-hex", journal_entries: [])
    end.to raise_error(Commerce::OfflineCash::Invalid)
  end

  it "rejects an unbounded entry list" do
    too_many = Array.new(Commerce::OfflineCash::Handoff::MAX_ENTRIES + 1) { |i| "entry-#{i}" }
    expect do
      described_class.call(pack: pack, actor: seller, device_id: device_id,
        journal_digest: digest, journal_entries: too_many)
    end.to raise_error(Commerce::OfflineCash::Invalid)
  end

  it "allows a cashier to confirm handoff after a manager void without re-releasing stock" do
    Commerce::OfflineCash::PackManager.void!(pack, manager: seller, reason: "lost")
    reserved_after_void = hold.reload.offline_reserved_quantity

    result = described_class.call(pack: pack.reload, actor: seller, device_id: device_id,
      journal_digest: digest, journal_entries: [])

    expect(result.replayed).to be(false)
    expect(pack.reload.handoff_confirmed_at).to be_present
    # The void released reservations; a post-void handoff must not touch them.
    expect(hold.reload.offline_reserved_quantity).to eq(reserved_after_void)
  end

  it "records an audit under the organization + event with the entry count" do
    described_class.call(pack: pack, actor: seller, device_id: device_id,
      journal_digest: digest, journal_entries: %w[a b c])

    audit = AuditLog.find_by!(action: "box_office.offline_pack_handoff_confirmed")
    expect(audit.actor_user_id).to eq(seller.id)
    expect(audit.event_id).to eq(event.id)
    expect(audit.organization_id).to eq(organization.id)
    expect(audit.metadata["entry_count"]).to eq(3)
    expect(audit.metadata["after_void"]).to be(false)
  end
end

# frozen_string_literal: true

require "rails_helper"
require "digest"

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
  let(:empty_digest) { Digest::SHA256.hexdigest("") }

  def canonical_digest(entries)
    Digest::SHA256.hexdigest(entries.map { |e| "#{e.fetch('uuid')}|#{e.fetch('digest')}" }.sort.join("\n"))
  end

  def entry(uuid: SecureRandom.uuid, digest: "a" * 64)
    { "uuid" => uuid, "digest" => digest }
  end

  describe ".record_digest" do
    # Shared fixed vector: the identical payload and hex digest are asserted
    # in hafapass_frontend/src/hooks/useOfflineCash.test.jsx. A JS
    # `Date#toISOString` emits 3 fractional digits, so Ruby must hash `.123Z`,
    # never `.123000Z`.
    let(:vector) do
      { pack_id: 15, uuid: "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa", tendered_cents: 2000, change_cents: 300,
        line_items: [{ ticket_type_id: 31, quantity: 1 }] }
    end
    let(:expected) { "8959cfaf39ea0ed139ffd865076f71ef9c4eff01f706e4f4d8d3fcb7de18c41e" }

    it "matches the shared browser vector for a millisecond ISO-8601 string" do
      expect(described_class.record_digest(**vector, occurred_at: "2026-12-02T01:30:00.123Z")).to eq(expected)
    end

    it "normalizes microsecond strings and Time values to the same millisecond payload" do
      expect(described_class.record_digest(**vector, occurred_at: "2026-12-02T01:30:00.123000Z")).to eq(expected)
      expect(described_class.record_digest(**vector, occurred_at: Time.utc(2026, 12, 2, 1, 30, 0, 123_000))).to eq(expected)
    end

    it "lowercases the uuid" do
      expect(described_class.record_digest(**vector.merge(uuid: vector[:uuid].upcase), occurred_at: "2026-12-02T01:30:00.123Z")).to eq(expected)
    end
  end

  it "stamps handoff_confirmed_at with the digest and bounded entries" do
    entries = [entry, entry]
    digest = canonical_digest(entries)
    result = described_class.call(pack: pack, actor: seller, device_id: device_id,
      journal_digest: digest, journal_entries: entries)

    pack.reload
    expect(result.replayed).to be(false)
    expect(pack.handoff_confirmed_at).to be_present
    expect(pack.handoff_journal_digest).to eq(digest)
    expect(pack.handoff_journal_entries.map { |e| e["uuid"] }).to match_array(entries.map { |e| e["uuid"] })
    expect(pack.closed_at).to be_present
  end

  it "returns the prior acknowledgement on an identical replay without re-releasing stock" do
    described_class.call(pack: pack, actor: seller, device_id: device_id,
      journal_digest: empty_digest, journal_entries: [])

    replay = described_class.call(pack: pack.reload, actor: seller, device_id: device_id,
      journal_digest: empty_digest, journal_entries: [])

    expect(replay.replayed).to be(true)
    expect(pack.reload.handoff_journal_digest).to eq(empty_digest)
    allocation = hold.reload
    expect(allocation.offline_reserved_quantity).to eq(0)
  end

  it "rejects a replay with a changed digest" do
    described_class.call(pack: pack, actor: seller, device_id: device_id,
      journal_digest: empty_digest, journal_entries: [])

    altered = [entry]
    expect do
      described_class.call(pack: pack.reload, actor: seller, device_id: device_id,
        journal_digest: canonical_digest(altered), journal_entries: altered)
    end.to raise_error(Commerce::OfflineCash::Conflict)
  end

  it "rejects a replay with the same digest but different entries" do
    entries_a = [entry(uuid: "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa")]
    digest_a = canonical_digest(entries_a)
    described_class.call(pack: pack, actor: seller, device_id: device_id,
      journal_digest: digest_a, journal_entries: entries_a)

    # Same digest shape but entries differ — a canonical digest would not
    # match; a replay that lies about the entries must 409.
    expect do
      described_class.call(pack: pack.reload, actor: seller, device_id: device_id,
        journal_digest: digest_a, journal_entries: [entry])
    end.to raise_error(Commerce::OfflineCash::Invalid)
  end

  it "refuses a request from a different device even with the same pack id" do
    expect do
      described_class.call(pack: pack, actor: seller, device_id: SecureRandom.uuid,
        journal_digest: empty_digest, journal_entries: [])
    end.to raise_error(Commerce::OfflineCash::WrongDevice)
  end

  it "refuses a request from a non-seller actor" do
    stranger = create(:user)
    expect do
      described_class.call(pack: pack, actor: stranger, device_id: device_id,
        journal_digest: empty_digest, journal_entries: [])
    end.to raise_error(Commerce::OfflineCash::Forbidden)
  end

  it "allows the original seller to confirm handoff even without a live :box_office permission" do
    # Issue the pack first (requires live box_office), then simulate the
    # seller losing their live grant: the signed pack + seller identity is
    # enough (`design-p1.md:122`).
    existing_pack = pack
    allow(OrganizationAuthorization).to receive(:permissions_for)
      .and_wrap_original do |original, **kwargs|
        permissions = original.call(**kwargs)
        kwargs[:user] == seller ? permissions.merge(box_office: false, scan: false) : permissions
      end

    result = described_class.call(pack: existing_pack, actor: seller, device_id: device_id,
      journal_digest: empty_digest, journal_entries: [])
    expect(result.replayed).to be(false)
    expect(existing_pack.reload.handoff_confirmed_at).to be_present
  end

  it "rejects malformed digest shapes" do
    expect do
      described_class.call(pack: pack, actor: seller, device_id: device_id,
        journal_digest: "not-hex", journal_entries: [])
    end.to raise_error(Commerce::OfflineCash::Invalid)
  end

  it "rejects a digest that does not match the canonical hash of entries" do
    entries = [entry]
    expect do
      described_class.call(pack: pack, actor: seller, device_id: device_id,
        journal_digest: "f" * 64, journal_entries: entries)
    end.to raise_error(Commerce::OfflineCash::Invalid)
  end

  it "rejects a malformed entry shape" do
    expect do
      described_class.call(pack: pack, actor: seller, device_id: device_id,
        journal_digest: empty_digest, journal_entries: ["not-a-tuple"])
    end.to raise_error(Commerce::OfflineCash::Invalid)
  end

  it "rejects an unbounded entry list" do
    too_many = Array.new(Commerce::OfflineCash::Handoff::MAX_ENTRIES + 1) { entry }
    expect do
      described_class.call(pack: pack, actor: seller, device_id: device_id,
        journal_digest: canonical_digest(too_many), journal_entries: too_many)
    end.to raise_error(Commerce::OfflineCash::Invalid)
  end

  it "allows a cashier to confirm handoff after a manager void without re-releasing stock" do
    Commerce::OfflineCash::PackManager.void!(pack, manager: seller, reason: "lost")
    reserved_after_void = hold.reload.offline_reserved_quantity

    result = described_class.call(pack: pack.reload, actor: seller, device_id: device_id,
      journal_digest: empty_digest, journal_entries: [])

    expect(result.replayed).to be(false)
    expect(pack.reload.handoff_confirmed_at).to be_present
    # The void released reservations; a post-void handoff must not touch them.
    expect(hold.reload.offline_reserved_quantity).to eq(reserved_after_void)
  end

  it "records an audit under the organization + event with the entry count" do
    entries = [entry, entry, entry]
    described_class.call(pack: pack, actor: seller, device_id: device_id,
      journal_digest: canonical_digest(entries), journal_entries: entries)

    audit = AuditLog.find_by!(action: "box_office.offline_pack_handoff_confirmed")
    expect(audit.actor_user_id).to eq(seller.id)
    expect(audit.event_id).to eq(event.id)
    expect(audit.organization_id).to eq(organization.id)
    expect(audit.metadata["entry_count"]).to eq(3)
    expect(audit.metadata["after_void"]).to be(false)
  end
end

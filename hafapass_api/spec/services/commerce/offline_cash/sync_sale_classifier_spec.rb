# frozen_string_literal: true

require "rails_helper"
require "digest"

RSpec.describe Commerce::OfflineCash::SyncSale, "classifier integration" do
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
  let(:key) { "box-office-#{device_id}" }
  let(:occurred_at) { Time.current.iso8601(6) }
  let(:sale_params) do
    { device_id: device_id, line_items: [{ ticket_type_id: ticket_type.id, quantity: 1 }],
      occurred_at: occurred_at, tendered_cents: 2000, change_cents: 0 }
  end

  def admitted_count(order)
    AdmissionAction.kind_admit.result_accepted.where(ticket_id: order.tickets.select(:id)).count
  end

  def tighten!(previous:, current:, effective_at:)
    AgeRuleCutoff.create!(admission_event_id: event.id, selling_ticket_type_id: ticket_type.id,
      revision: 2, previous_min_age: previous, current_min_age: current,
      provenance: "locked_edit", effective_at: effective_at, observed_at: effective_at)
  end

  it "admits normally when no cutoff history exists on an all-ages event (:eligible)" do
    result = described_class.call(pack: pack, key: key, parameters: sale_params)
    expect(admitted_count(result.order)).to eq(1)
    expect(result.order.offline_cash_details["manager_review"]).to be(false)
    expect(result.order.offline_cash_details["cart_decision"]).to eq("eligible")
  end

  it "routes to manager review when any line is post-cutoff (no automatic admission)" do
    pack  # ensure pack is created before cutoff row
    tighten!(previous: 0, current: 18, effective_at: 1.minute.ago)

    result = described_class.call(pack: pack.reload, key: key, parameters: sale_params)

    expect(admitted_count(result.order)).to eq(0)
    details = result.order.offline_cash_details
    expect(details["manager_review"]).to be(true)
    expect(details["cart_decision"]).to eq("post_cutoff")
    expect(details["per_line_decisions"].first["reason"]).to eq("age_rule_cutoff_post")
  end

  it "routes a mixed cart (1 eligible all-ages line + 1 post-cutoff restricted line) to manager review with zero automatic admissions" do
    hold # primary hold exists
    second_type = create(:ticket_type, event: event, quantity_available: 10, price_cents: 2000)
    second_hold = second_type.inventory_allocations.build
    InventoryAllocationManager.new(second_hold).save!(name: "Door", purpose: "box_office",
      sales_location: "Door", quantity: 5)
    mixed_pack = Commerce::OfflineCash::PackManager.issue!(event: event, seller: seller,
      device_id: SecureRandom.uuid, location: "Door",
      line_items: [{ ticket_type_id: ticket_type.id, quantity: 1 },
                   { ticket_type_id: second_type.id, quantity: 1 }])
    # Line 1 (`ticket_type`): NO cutoff row → read-time fallback with the
    # current all-ages effective rule returns :eligible.
    # Line 2 (`second_type`): a known pre-pack tightening → :post_cutoff.
    AgeRuleCutoff.create!(admission_event_id: event.id, selling_ticket_type_id: second_type.id,
      revision: 2, previous_min_age: 0, current_min_age: 18,
      provenance: "locked_edit", effective_at: mixed_pack.opens_at - 5.minutes, observed_at: 1.minute.ago)

    result = described_class.call(pack: mixed_pack.reload, key: "box-office-#{mixed_pack.device_id}",
      parameters: { device_id: mixed_pack.device_id,
        line_items: [{ ticket_type_id: ticket_type.id, quantity: 1 },
          { ticket_type_id: second_type.id, quantity: 1 }],
        occurred_at: occurred_at, tendered_cents: 4000, change_cents: 0 })

    details = result.order.offline_cash_details
    expect(admitted_count(result.order)).to eq(0)
    expect(details["cart_decision"]).to eq("post_cutoff")
    expect(details["manager_review"]).to be(true)

    per_line = details["per_line_decisions"].to_h { |decision| [decision["ticket_type_id"], decision["result"]] }
    expect(per_line.fetch(ticket_type.id)).to eq("eligible")
    expect(per_line.fetch(second_type.id)).to eq("post_cutoff")
  end

  it "flags a signed v1 upload against a preexisting_unknown baseline as ambiguous" do
    # Build a real v1 pack: the same shape outgoing builds would issue.
    v1_pack = pack
    v1_pack.update_columns(pack_version: 1)
    AgeRuleCutoff.create!(admission_event_id: event.id, selling_ticket_type_id: ticket_type.id,
      revision: 1, previous_min_age: 18, current_min_age: 18,
      provenance: "preexisting_unknown", effective_at: nil, observed_at: 2.hours.ago)
    # Reload so the signed snapshot on upload reflects pack_version: 1.
    v1_signed = OfflineCashPack.find(v1_pack.id)
    # The signed_token must verify as v1.
    verifier = OfflineCashPack.verifier
    payload = verifier.verify(v1_signed.signed_token, purpose: "offline_cash_pack")
    expect(payload).not_to include("pack_version") # v1 has no pack_version in its snapshot

    result = described_class.call(pack: v1_signed, key: key, parameters: sale_params)

    expect(admitted_count(result.order)).to eq(0)
    details = result.order.offline_cash_details
    expect(details["manager_review"]).to be(true)
    expect(details["cart_decision"]).to eq("ambiguous")
    expect(details["pack_version"]).to eq(1)
  end

  it "uploads from a real legacy-shaped v1 signed token resolved through find_pack" do
    legacy = pack
    # Strip the v2-only line evidence so the stored lines look like an
    # outgoing (pre-p1.07) pack, then sign the legacy snapshot shape by hand
    # (no pack_version key) rather than via signed_snapshot.
    lines = legacy.lines.map { |line| line.except("min_age", "rule_version") }
    legacy.update_columns(pack_version: 1, lines: lines)
    legacy.reload
    legacy_snapshot = {
      "id" => legacy.id, "event_id" => legacy.event_id, "seller_id" => legacy.seller_id,
      "device_id" => legacy.device_id, "sales_location" => legacy.sales_location,
      "opens_at" => legacy.opens_at.iso8601(6), "expires_at" => legacy.expires_at.iso8601(6),
      "lines" => lines.map { |line| line.except("remaining") }
    }
    token = OfflineCashPack.verifier.generate(legacy_snapshot, purpose: "offline_cash_pack")
    expect(legacy_snapshot).not_to include("pack_version")

    resolved = Commerce::OfflineCash.find_pack(event_id: event.id, seller: seller, token: token)
    expect(resolved.id).to eq(legacy.id)
    expect(resolved).to be_legacy_v1

    # Event has no cutoff history and is all-ages: an unsealed v1 upload
    # still classifies through the read-time fallback and admits.
    result = described_class.call(pack: resolved, key: key, parameters: sale_params)
    expect(result.order.offline_cash_details["pack_version"]).to eq(1)
    expect(result.order.offline_cash_details["cart_decision"]).to eq("eligible")
    expect(admitted_count(result.order)).to eq(1)
  end

  it "treats an uppercase spelling of the same device UUID as the same idempotent order (no duplicate)" do
    pack
    first = described_class.call(pack: pack.reload, key: key, parameters: sale_params)
    expect(first.order.cash_sale_key).to eq(key)

    upper_key = "box-office-#{device_id.upcase}"
    expect(upper_key).not_to eq(key)
    replay = nil
    expect do
      replay = described_class.call(pack: pack.reload, key: upper_key, parameters: sale_params)
    end.not_to change(Order, :count)

    expect(replay.replayed).to be(true)
    expect(replay.order.id).to eq(first.order.id)
  end

  it "stores an uppercase-spelled new key in lowercase so later lowercase replays match" do
    pack
    upper_key = "box-office-#{device_id.upcase}"

    first = described_class.call(pack: pack.reload, key: upper_key, parameters: sale_params)
    expect(first.order.cash_sale_key).to eq(key)

    again = described_class.call(pack: pack.reload, key: key, parameters: sale_params)
    expect(again.replayed).to be(true)
    expect(again.order.id).to eq(first.order.id)
  end

  it "recovers an online sale whose stored cash_sale_key differs from the upload only by case" do
    pack
    online = Commerce::CashSaleCreator.call(event: event, user: seller,
      idempotency_key: key,
      parameters: { line_items: [{ ticket_type_id: ticket_type.id, quantity: 1 }],
        admit_now: true, sales_location: "Door", payment_method: "door_cash", buyer_name: "Walk-in",
        buyer_email: "walkin-case@boxoffice.local" })
    upper_key = "box-office-#{device_id.upcase}"
    online.order.update_columns(cash_sale_key: upper_key)

    result = nil
    expect do
      result = described_class.call(pack: pack.reload, key: key,
        parameters: sale_params.merge(recover_online: true))
    end.not_to change(Order, :count)

    expect(result.order.id).to eq(online.order.id)
    expect(result.order.offline_cash_details["recovered_online"]).to be(true)
  end

  it "finds an uppercase-synced offline order on the online cash route and conflicts instead of creating a second order" do
    pack
    upper_key = "box-office-#{device_id.upcase}"
    offline = described_class.call(pack: pack.reload, key: upper_key, parameters: sale_params)
    expect(offline.order.cash_sale_key).to eq(key)

    # The offline sale carries the device's own request digest, so the online
    # route must recognize the order (not sell again) and refuse the mismatch.
    expect do
      expect do
        Commerce::CashSaleCreator.call(event: event, user: seller, idempotency_key: upper_key,
          parameters: { line_items: [{ ticket_type_id: ticket_type.id, quantity: 1 }], sales_location: "Door",
            payment_method: "door_cash", buyer_name: "Walk-in", buyer_email: "walkin-upper@boxoffice.local" })
      end.to raise_error(Commerce::CashSaleCreator::Conflict)
    end.not_to change(Order, :count)
  end

  it "keeps non-UUID idempotency keys exact on the online cash route" do
    pack
    params = { line_items: [{ ticket_type_id: ticket_type.id, quantity: 1 }], sales_location: "Door",
      payment_method: "door_cash", buyer_name: "Walk-in", buyer_email: "walkin-exact@boxoffice.local" }
    first = Commerce::CashSaleCreator.call(event: event, user: seller, idempotency_key: "Counter-A", parameters: params)
    other = Commerce::CashSaleCreator.call(event: event, user: seller, idempotency_key: "counter-a", parameters: params)

    expect(other.replayed).to be(false)
    expect(other.order.id).not_to eq(first.order.id)
    expect(first.order.cash_sale_key).to eq("Counter-A")
  end

  it "refuses to guess between rows that differ only by key case" do
    pack
    first = described_class.call(pack: pack.reload, key: key, parameters: sale_params)
    expect(first.order.cash_sale_key).to eq(key)
    create(:order, event: event, cash_sale_key: "box-office-#{device_id.upcase}")

    expect do
      described_class.call(pack: pack.reload, key: key, parameters: sale_params)
    end.to raise_error(Commerce::OfflineCash::Conflict)
  end

  it "replays an identical digest and returns the original disposition (no second admission)" do
    pack
    tighten!(previous: 0, current: 18, effective_at: 1.minute.ago)

    first = described_class.call(pack: pack.reload, key: key, parameters: sale_params)
    expect(first.replayed).to be(false)

    second = described_class.call(pack: pack.reload, key: key, parameters: sale_params)
    expect(second.replayed).to be(true)
    expect(second.order.id).to eq(first.order.id)
    expect(admitted_count(second.order)).to eq(0)
  end

  it "rejects a client-reported occurred_at outside the pack's valid window (backward clock jump before opens_at)" do
    pack
    tighten!(previous: 0, current: 18, effective_at: 30.minutes.ago)

    # Client sends occurred_at a year ago — before the pack's opens_at, so
    # validate_sale_time! raises Invalid before classification.
    params_with_backdate = sale_params.merge(occurred_at: 365.days.ago.iso8601(6))
    expect {
      described_class.call(pack: pack.reload, key: key, parameters: params_with_backdate)
    }.to raise_error(Commerce::OfflineCash::Invalid)
  end

  it "cannot bypass a cutoff by sending a pre-tightening client occurred_at inside the pack window" do
    # Backdate the pack to 30 minutes ago; the tightening lands 10 minutes
    # ago (inside the pack window). A trusting classifier that used the
    # browser-reported occurred_at as the LOWER bound would see
    # occurred_at < cutoff and return :eligible. The real classifier uses
    # the server-side upper bound `Time.current` for unsealed uploads, so
    # the possible interval straddles the cutoff -> :ambiguous.
    pack.update_columns(opens_at: 30.minutes.ago, created_at: 30.minutes.ago)
    tighten!(previous: 0, current: 18, effective_at: 10.minutes.ago)

    # Client reports a timestamp 25 minutes ago — before the tightening
    # yet inside the pack window. The upload arrives at `Time.current`,
    # which is well AFTER the tightening.
    backdated = (Time.current - 25.minutes).iso8601(6)
    result = described_class.call(pack: pack.reload, key: key, parameters: sale_params.merge(occurred_at: backdated))

    details = result.order.offline_cash_details
    expect(details["cart_decision"]).to eq("ambiguous")
    expect(details["manager_review"]).to be(true)
    expect(admitted_count(result.order)).to eq(0)
  end

  it "classifies a sealed pre-cutoff upload (uploaded after tightening) as :eligible and stamps id_check_not_recorded" do
    # Seal the pack BEFORE the tightening, then upload AFTER the tightening.
    v2_pack = pack
    sale_uuid = SecureRandom.uuid
    pack_opened_at = 30.minutes.ago
    sealed_at = 10.minutes.ago
    sealed_occurred_at = (sealed_at - 1.minute).iso8601(6)
    # Backdate the pack so the sealed sale sits inside the window.
    v2_pack.update_columns(opens_at: pack_opened_at, created_at: pack_opened_at)
    # Canonical per-record digest — the exact shape SyncSale recomputes from
    # the upload. Content binding: a sealed entry proves the UUID + the
    # exact sale content, not just the UUID.
    canonical_digest = Commerce::OfflineCash::Handoff.record_digest(
      pack_id: v2_pack.id, uuid: sale_uuid, occurred_at: sealed_occurred_at,
      tendered_cents: 2000, change_cents: 0,
      line_items: [{ ticket_type_id: ticket_type.id, quantity: 1 }]
    )
    entry = { "uuid" => sale_uuid, "digest" => canonical_digest }
    v2_pack.update!(
      closed_at: sealed_at,
      handoff_confirmed_at: sealed_at,
      handoff_journal_digest: Digest::SHA256.hexdigest("#{sale_uuid}|#{canonical_digest}"),
      handoff_journal_entries: [entry]
    )
    # Tightening is AFTER the seal — the sealed entry proves a pre-cutoff
    # upper bound even though the upload arrives post-tightening. The event
    # must actually be restricted now so IdEvidence.scope is non-nil and the
    # admitter stamps id_check_not_recorded.
    tighten!(previous: 0, current: 18, effective_at: 1.minute.ago)
    event.update_columns(age_restriction: 1, age_rule_version: event.age_rule_version + 1)

    sealed_key = "box-office-#{sale_uuid}"
    result = described_class.call(pack: v2_pack.reload, key: sealed_key,
      parameters: sale_params.merge(occurred_at: sealed_occurred_at))

    details = result.order.offline_cash_details
    expect(details["cart_decision"]).to eq("eligible")
    expect(details["manager_review"]).to be(false)
    expect(admitted_count(result.order)).to eq(1)
    admission = AdmissionAction.where(ticket_id: result.order.tickets.select(:id)).first
    expect(admission.id_check_outcome).to eq("id_check_not_recorded")
  end

  it "rejects a sealed UUID uploaded with tampered content (digest mismatch) after tightening" do
    # A seller seals a phantom UUID at handoff and then tries to upload a
    # completely different sale under that UUID after the cutoff. The
    # content digest must not match, so sealed_upload? returns false and
    # the upload is classified by the normal post-tightening path.
    v2_pack = pack
    sale_uuid = SecureRandom.uuid
    pack_opened_at = 30.minutes.ago
    sealed_at = 10.minutes.ago
    v2_pack.update_columns(opens_at: pack_opened_at, created_at: pack_opened_at)
    # Seal entry claims the sale was 1 ticket for `ticket_type` at 2000c.
    canonical = Commerce::OfflineCash::Handoff.record_digest(
      pack_id: v2_pack.id, uuid: sale_uuid, occurred_at: (sealed_at - 1.minute).iso8601(6),
      tendered_cents: 2000, change_cents: 0,
      line_items: [{ ticket_type_id: ticket_type.id, quantity: 1 }]
    )
    entry = { "uuid" => sale_uuid, "digest" => canonical }
    v2_pack.update!(
      closed_at: sealed_at,
      handoff_confirmed_at: sealed_at,
      handoff_journal_digest: Digest::SHA256.hexdigest("#{sale_uuid}|#{canonical}"),
      handoff_journal_entries: [entry]
    )
    tighten!(previous: 0, current: 18, effective_at: 1.minute.ago)
    event.update_columns(age_restriction: 1, age_rule_version: event.age_rule_version + 1)

    # Upload says 2 tickets — different content under the same UUID.
    tampered_params = sale_params.merge(
      occurred_at: (sealed_at - 1.minute).iso8601(6),
      line_items: [{ ticket_type_id: ticket_type.id, quantity: 2 }],
      tendered_cents: 4000
    )
    # Tampered uploads after a legacy close/seal are refused outright because
    # the pack has been closed and sealed_upload? is false.
    expect {
      described_class.call(pack: v2_pack.reload, key: "box-office-#{sale_uuid}", parameters: tampered_params)
    }.to raise_error(Commerce::OfflineCash::Invalid)
  end

  it "classifies an exact online-sale recovery on a restricted event as its original disposition (no re-route)" do
    # Pre-create an online order; the sync is a recovery, not a new sale.
    tighten!(previous: 0, current: 18, effective_at: 1.minute.ago)
    pack
    online = Commerce::CashSaleCreator.call(event: event, user: seller,
      idempotency_key: "box-office-#{device_id}",
      parameters: { line_items: [{ ticket_type_id: ticket_type.id, quantity: 1 }],
        admit_now: true, sales_location: "Door", payment_method: "door_cash", buyer_name: "Walk-in", buyer_email: "walkin-recover@boxoffice.local" })
    expect(online.order.sales_location).to eq("Door")
    # Recovery upload must find the existing order (not reclassify or re-route).
    result = described_class.call(pack: pack.reload, key: "box-office-#{device_id}",
      parameters: sale_params.merge(recover_online: true))
    expect(result.order.id).to eq(online.order.id)
    expect(result.order.offline_cash_details["recovered_online"]).to be(true)
    expect(result.order.offline_cash_details["cart_decision"]).to eq("eligible")
  end
end

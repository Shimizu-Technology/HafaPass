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

  it "routes a mixed cart with one post-cutoff line to manager review with zero automatic admissions" do
    hold # ensure the primary hold exists
    second_type = create(:ticket_type, event: event, quantity_available: 10, price_cents: 2000)
    second_hold = second_type.inventory_allocations.build
    InventoryAllocationManager.new(second_hold).save!(name: "Door", purpose: "box_office",
      sales_location: "Door", quantity: 5)
    mixed_pack = Commerce::OfflineCash::PackManager.issue!(event: event, seller: seller,
      device_id: SecureRandom.uuid, location: "Door",
      line_items: [{ ticket_type_id: ticket_type.id, quantity: 1 },
                   { ticket_type_id: second_type.id, quantity: 1 }])
    # The first line sits in a proven all-ages window; the second line has a
    # tightening before the pack opened, so it is :post_cutoff.
    tighten!(previous: 0, current: 18, effective_at: mixed_pack.opens_at - 10.minutes)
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

  it "classifies a backward clock jump INSIDE the valid pack window by server lower bound, not the client clock" do
    # Backdate the pack to 30 minutes ago so inside-the-window occurred_at
    # values precede the tightening but after opens_at.
    pack.update_columns(opens_at: 30.minutes.ago, created_at: 30.minutes.ago)
    # Tightening is BEFORE the pack opened, so the pack's server lower bound
    # (pack.opens_at) sits at/after the cutoff: every sale inside the window
    # is provably :post_cutoff.
    tighten!(previous: 0, current: 18, effective_at: 1.hour.ago)

    # Client sends an occurred_at 5 minutes before now (inside the window),
    # which is a backward jump relative to the server clock but still valid.
    inside_window = (Time.current - 5.minutes).iso8601(6)
    result = described_class.call(pack: pack.reload, key: key, parameters: sale_params.merge(occurred_at: inside_window))

    details = result.order.offline_cash_details
    expect(details["cart_decision"]).to eq("post_cutoff")
    expect(details["manager_review"]).to be(true)
  end

  it "classifies a sealed pre-cutoff upload (uploaded after tightening) as :eligible and stamps id_check_not_recorded" do
    # Seal the pack BEFORE the tightening, then upload AFTER the tightening.
    v2_pack = pack
    sale_uuid = SecureRandom.uuid
    pack_opened_at = 30.minutes.ago
    sealed_at = 10.minutes.ago
    entry = { "uuid" => sale_uuid, "digest" => "f" * 64 }
    # Backdate the pack's open instant so the sealed sale can sit inside it.
    v2_pack.update_columns(opens_at: pack_opened_at, created_at: pack_opened_at)
    v2_pack.update!(
      closed_at: sealed_at,
      handoff_confirmed_at: sealed_at,
      handoff_journal_digest: Digest::SHA256.hexdigest("#{sale_uuid}|#{'f' * 64}"),
      handoff_journal_entries: [entry]
    )
    # Tightening is AFTER the seal — the sealed entry proves a pre-cutoff
    # upper bound even though the upload arrives post-tightening. The event
    # must actually be restricted now so IdEvidence.scope is non-nil and the
    # admitter stamps id_check_not_recorded.
    tighten!(previous: 0, current: 18, effective_at: 1.minute.ago)
    event.update_columns(age_restriction: 1, age_rule_version: event.age_rule_version + 1)

    sealed_key = "box-office-#{sale_uuid}"
    # The sale happened between the pack's opens_at and the seal — well
    # before the tightening.
    result = described_class.call(pack: v2_pack.reload, key: sealed_key,
      parameters: sale_params.merge(occurred_at: (sealed_at - 1.minute).iso8601(6)))

    details = result.order.offline_cash_details
    expect(details["cart_decision"]).to eq("eligible")
    expect(details["manager_review"]).to be(false)
    expect(admitted_count(result.order)).to eq(1)
    # The admission must record id_check_not_recorded on a post-tightening
    # admission of a pre-cutoff eligible sale (design-p1.md:126).
    admission = AdmissionAction.where(ticket_id: result.order.tickets.select(:id)).first
    expect(admission.id_check_outcome).to eq("id_check_not_recorded")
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

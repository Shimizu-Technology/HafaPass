# frozen_string_literal: true

require "rails_helper"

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

  it "admits normally when no cutoff history exists (:eligible)" do
    result = described_class.call(pack: pack, key: key, parameters: sale_params)
    expect(admitted_count(result.order)).to eq(1)
    expect(result.order.offline_cash_details["manager_review"]).to be(false)
    expect(result.order.offline_cash_details["cart_decision"]).to eq("eligible")
  end

  it "routes to manager review when any line is post-cutoff (no automatic admission)" do
    pack  # ensure pack is created before cutoff row
    AgeRuleCutoff.create!(admission_event_id: event.id, selling_ticket_type_id: ticket_type.id,
      revision: 2, previous_min_age: 0, current_min_age: 18,
      provenance: "locked_edit", effective_at: 1.minute.ago, observed_at: 1.minute.ago)

    result = described_class.call(pack: pack.reload, key: key, parameters: sale_params)

    expect(admitted_count(result.order)).to eq(0)
    details = result.order.offline_cash_details
    expect(details["manager_review"]).to be(true)
    expect(details["cart_decision"]).to eq("post_cutoff")
    expect(details["per_line_decisions"].first["reason"]).to eq("age_rule_cutoff_post")
  end

  it "flags a signed v1 upload against a preexisting_unknown baseline as ambiguous" do
    pack
    # A pre-deploy pack for an already-restricted event: baseline is unknown
    # and no historical evidence is attached. Classifier returns :ambiguous.
    AgeRuleCutoff.create!(admission_event_id: event.id, selling_ticket_type_id: ticket_type.id,
      revision: 1, previous_min_age: 18, current_min_age: 18,
      provenance: "preexisting_unknown", effective_at: nil, observed_at: 2.hours.ago)

    result = described_class.call(pack: pack.reload, key: key, parameters: sale_params)

    expect(admitted_count(result.order)).to eq(0)
    details = result.order.offline_cash_details
    expect(details["manager_review"]).to be(true)
    expect(details["cart_decision"]).to eq("ambiguous")
  end

  it "replays an identical digest and returns the original disposition (no second admission)" do
    pack
    AgeRuleCutoff.create!(admission_event_id: event.id, selling_ticket_type_id: ticket_type.id,
      revision: 2, previous_min_age: 0, current_min_age: 18,
      provenance: "locked_edit", effective_at: 1.minute.ago, observed_at: 1.minute.ago)

    first = described_class.call(pack: pack.reload, key: key, parameters: sale_params)
    expect(first.replayed).to be(false)

    second = described_class.call(pack: pack.reload, key: key, parameters: sale_params)
    expect(second.replayed).to be(true)
    expect(second.order.id).to eq(first.order.id)
    expect(admitted_count(second.order)).to eq(0)
  end

  it "ignores a client-reported occurred_at in the past (backward clock jump) — lower bound from the pack still governs" do
    pack
    # Cutoff after the pack opened: pack.opens_at is ~1h ago so lower bound is
    # pack.opens_at. If cutoff.effective_at > pack.opens_at the result is
    # ambiguous (sale could have happened before or after cutoff).
    AgeRuleCutoff.create!(admission_event_id: event.id, selling_ticket_type_id: ticket_type.id,
      revision: 2, previous_min_age: 0, current_min_age: 18,
      provenance: "locked_edit",
      effective_at: 30.minutes.ago, observed_at: 30.minutes.ago)

    # Client sends occurred_at of a year ago — must not override the proven
    # server-side lower bound (pack.opens_at ~ 1h ago).
    params_with_backdate = sale_params.merge(occurred_at: 365.days.ago.iso8601(6))
    expect {
      described_class.call(pack: pack.reload, key: key, parameters: params_with_backdate)
    }.to raise_error(Commerce::OfflineCash::Invalid)
  end
end

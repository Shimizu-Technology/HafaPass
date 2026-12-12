# frozen_string_literal: true

require "rails_helper"

RSpec.describe AgeRuleCutoffsBackfillJob do
  include ActiveJob::TestHelper

  let(:organizer) { create(:organizer_profile) }
  let(:organization) { organizer.organization }

  def restricted_event(min_age: :eighteen_plus)
    create(:event, :published, organizer_profile: organizer, age_restriction: min_age,
      starts_at: 30.minutes.from_now, ends_at: 5.hours.from_now)
  end

  it "seeds preexisting_unknown baselines for restricted events in a bounded batch" do
    event = restricted_event
    create(:ticket_type, event: event)

    expect {
      described_class.perform_now(organization_id: organization.id, batch_size: 25)
    }.to change { AgeRuleCutoff.count }.from(0).to(1)

    row = AgeRuleCutoff.first
    expect(row.provenance).to eq("preexisting_unknown")
    expect(row.effective_at).to be_nil
    expect(row.current_min_age).to eq(18)
  end

  it "re-enqueues a follow-up job when the batch filled completely" do
    # Three events, batch size 2 → first run processes two, re-enqueues.
    3.times { create(:ticket_type, event: restricted_event) }

    expect {
      described_class.perform_now(organization_id: organization.id, batch_size: 2)
    }.to have_enqueued_job(described_class)
  end

  it "stops cleanly when the batch was not full (no trailing empty job)" do
    # Two events, batch size 5 → single partial batch, nothing to re-enqueue.
    2.times { create(:ticket_type, event: restricted_event) }

    expect {
      described_class.perform_now(organization_id: organization.id, batch_size: 5)
    }.not_to have_enqueued_job(described_class)
  end

  it "clamps an oversized batch_size to the service maximum and passes the clamped size on" do
    allow(AgeRuleCutoffs::Backfill).to receive(:run!).and_call_original

    described_class.perform_now(organization_id: organization.id, batch_size: 10_000)

    expect(AgeRuleCutoffs::Backfill).to have_received(:run!)
      .with(hash_including(batch_size: AgeRuleCutoffs::Backfill::MAX_BATCH_SIZE))
  end

  it "clamps a zero or negative batch_size up to one" do
    allow(AgeRuleCutoffs::Backfill).to receive(:run!).and_call_original

    described_class.perform_now(organization_id: organization.id, batch_size: 0)

    expect(AgeRuleCutoffs::Backfill).to have_received(:run!).with(hash_including(batch_size: 1))
  end

  it "skips historical evidence rows without a valid previous_min_age instead of wedging" do
    event = restricted_event
    type = create(:ticket_type, event: event)

    # Caller supplied a key but omitted previous_min_age — must not raise.
    expect {
      described_class.perform_now(organization_id: organization.id, batch_size: 5,
        historical_evidence: { "#{event.id}:#{type.id}" => { "effective_at" => 2.hours.ago.iso8601 } })
    }.not_to raise_error

    expect(AgeRuleCutoff.where(admission_event_id: event.id).first.provenance).to eq("preexisting_unknown")
  end

  it "ignores non-existent organizations without error" do
    expect {
      described_class.perform_now(organization_id: 0)
    }.not_to raise_error
  end
end

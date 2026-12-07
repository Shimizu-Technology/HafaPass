# frozen_string_literal: true

require "rails_helper"

RSpec.describe AgeRuleCutoffs::Backfill do
  let(:organizer) { create(:organizer_profile) }
  let(:organization) { organizer.organization }

  def restricted_event
    create(:event, :published, organizer_profile: organizer, age_restriction: :eighteen_plus)
  end

  def all_ages_event
    create(:event, :published, organizer_profile: organizer, age_restriction: :all_ages)
  end

  it "seeds a preexisting_unknown baseline for each affected pair when no evidence is given" do
    event = restricted_event
    type = create(:ticket_type, event: event)

    progress = described_class.run!(organization: organization, starting_after: 0, batch_size: 25)

    expect(progress.processed_event_ids).to include(event.id)
    expect(progress.written_rows).to eq(1)
    row = AgeRuleCutoff.find_by!(admission_event_id: event.id, selling_ticket_type_id: type.id)
    expect(row.provenance).to eq("preexisting_unknown")
    expect(row.effective_at).to be_nil
    expect(row.current_min_age).to eq(18)
  end

  it "uses historical_evidence when a trustworthy effective instant is supplied" do
    event = restricted_event
    type = create(:ticket_type, event: event)
    effective_at = 60.days.ago.change(usec: 0)

    progress = described_class.run!(
      organization: organization, starting_after: 0, batch_size: 25,
      historical_evidence: { [event.id, type.id] => { effective_at: effective_at, previous_min_age: 0 } }
    )

    expect(progress.written_rows).to eq(1)
    row = AgeRuleCutoff.find_by!(admission_event_id: event.id, selling_ticket_type_id: type.id)
    expect(row.provenance).to eq("historical_evidence")
    expect(row.effective_at.to_i).to eq(effective_at.to_i)
    expect(row.previous_min_age).to eq(0)
    expect(row.current_min_age).to eq(18)
  end

  it "writes nothing for an all-ages event" do
    event = all_ages_event
    create(:ticket_type, event: event)

    progress = described_class.run!(organization: organization, starting_after: 0, batch_size: 25)

    expect(progress.processed_event_ids).to include(event.id)
    expect(progress.written_rows).to eq(0)
    expect(AgeRuleCutoff.count).to eq(0)
  end

  it "is idempotent: a second pass over the same baseline writes no new rows" do
    event = restricted_event
    create(:ticket_type, event: event)
    described_class.run!(organization: organization, starting_after: 0, batch_size: 25)

    expect { described_class.run!(organization: organization, starting_after: 0, batch_size: 25) }
      .not_to change(AgeRuleCutoff, :count)
  end

  it "is resumable: starting_after skips already-processed admission events" do
    event1 = restricted_event
    event2 = restricted_event
    create(:ticket_type, event: event1)
    create(:ticket_type, event: event2)

    first = described_class.run!(organization: organization, starting_after: 0, batch_size: 1)
    expect(first.processed_event_ids).to eq([event1.id])

    second = described_class.run!(organization: organization, starting_after: first.last_event_id, batch_size: 1)
    expect(second.processed_event_ids).to eq([event2.id])
    expect(AgeRuleCutoff.pluck(:admission_event_id).uniq.sort).to eq([event1.id, event2.id].sort)
  end

  it "never overwrites a newer locked_edit row at the current revision" do
    event = restricted_event
    type = create(:ticket_type, event: event)
    AgeRuleCutoff.create!(
      admission_event_id: event.id, selling_ticket_type_id: type.id,
      revision: event.age_rule_version, previous_min_age: 0, current_min_age: 18,
      provenance: "locked_edit", effective_at: 1.hour.ago, observed_at: 1.hour.ago
    )

    expect { described_class.run!(organization: organization, starting_after: 0) }
      .not_to change(AgeRuleCutoff, :count)

    row = AgeRuleCutoff.find_by!(admission_event_id: event.id, selling_ticket_type_id: type.id)
    expect(row.provenance).to eq("locked_edit")
  end

  it "stamps rows for every pass ticket type that includes the admission event" do
    admission_event = restricted_event
    selling_event = all_ages_event
    direct_type = create(:ticket_type, event: admission_event)
    pass_type = create(:ticket_type, event: selling_event, is_pass: true)
    TicketTypeIncludedEvent.create!(ticket_type: pass_type, included_event: admission_event)

    progress = described_class.run!(organization: organization, starting_after: 0, batch_size: 25)

    pairs = AgeRuleCutoff.where(admission_event_id: admission_event.id).pluck(:selling_ticket_type_id)
    expect(pairs).to contain_exactly(direct_type.id, pass_type.id)
    expect(progress.written_rows).to eq(2)
  end
end

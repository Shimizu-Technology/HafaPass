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

  it "advances the cursor past drafts (never-published) so later published events are reached across batches" do
    # Two drafts followed by a published restricted event. With batch_size: 2
    # the first batch only has drafts (never-published → skipped). The scan
    # count still advances the cursor so the second batch reaches the
    # published event. If the job stopped when `processed_event_ids.size <
    # batch_size`, batch 1 would terminate the run and the published event
    # would never get a baseline.
    draft_a = create(:event, organizer_profile: organizer, age_restriction: :eighteen_plus, status: :draft)
    create(:ticket_type, event: draft_a)
    draft_b = create(:event, organizer_profile: organizer, age_restriction: :eighteen_plus, status: :draft)
    create(:ticket_type, event: draft_b)
    published = restricted_event
    published_type = create(:ticket_type, event: published)

    first = described_class.run!(organization: organization, starting_after: 0, batch_size: 2)
    expect(first.scanned_count).to eq(2)
    expect(first.processed_event_ids).to be_empty
    expect(first.last_event_id).to eq(draft_b.id)

    second = described_class.run!(organization: organization, starting_after: first.last_event_id, batch_size: 2)
    expect(second.scanned_count).to eq(1)
    expect(second.processed_event_ids).to include(published.id)
    expect(AgeRuleCutoff.find_by(admission_event_id: published.id, selling_ticket_type_id: published_type.id)).to be_present
  end

  describe "unusable historical evidence falls back to preexisting_unknown" do
    {
      "a malformed previous_min_age string" => { "previous_min_age" => "abc", "effective_at" => 2.days.ago.iso8601 },
      "a float previous_min_age" => { "previous_min_age" => 1.5, "effective_at" => 2.days.ago.iso8601 },
      "a boolean previous_min_age" => { "previous_min_age" => true, "effective_at" => 2.days.ago.iso8601 },
      "an out-of-set previous_min_age" => { "previous_min_age" => 16, "effective_at" => 2.days.ago.iso8601 },
      "a malformed effective_at" => { "previous_min_age" => 0, "effective_at" => "not-a-time" },
      "a non-string effective_at" => { "previous_min_age" => 0, "effective_at" => 12_345 },
      "a future-dated effective_at" => { "previous_min_age" => 0, "effective_at" => 3.days.from_now.iso8601 }
    }.each do |label, evidence|
      it "ignores #{label} without raising" do
        event = restricted_event
        type = create(:ticket_type, event: event)

        expect do
          described_class.run!(organization: organization, starting_after: 0, batch_size: 25,
            historical_evidence: { "#{event.id}:#{type.id}" => evidence })
        end.not_to raise_error

        row = AgeRuleCutoff.find_by!(admission_event_id: event.id, selling_ticket_type_id: type.id)
        expect(row.provenance).to eq("preexisting_unknown")
        expect(row.effective_at).to be_nil
      end
    end

    it "still accepts exact integer and integer-string previous_min_age with a past effective_at" do
      event = restricted_event
      type = create(:ticket_type, event: event)
      other = create(:ticket_type, event: event)
      past = 2.days.ago.iso8601

      described_class.run!(organization: organization, starting_after: 0, batch_size: 25, historical_evidence: {
        "#{event.id}:#{type.id}" => { "previous_min_age" => 0, "effective_at" => past },
        "#{event.id}:#{other.id}" => { "previous_min_age" => "21", "effective_at" => past }
      })

      rows = AgeRuleCutoff.where(admission_event_id: event.id).index_by(&:selling_ticket_type_id)
      expect(rows.fetch(type.id)).to have_attributes(provenance: "historical_evidence", previous_min_age: 0)
      expect(rows.fetch(other.id)).to have_attributes(provenance: "historical_evidence", previous_min_age: 21)
    end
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

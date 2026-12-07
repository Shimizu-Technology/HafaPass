# frozen_string_literal: true

require "rails_helper"

RSpec.describe AgeRuleCutoffs::TypeOverrideTightening do
  let(:organizer) { create(:organizer_profile) }
  let(:organization) { organizer.organization }
  let(:actor) { organizer.user }
  let(:event) { create(:event, :published, organizer_profile: organizer, age_restriction: :all_ages) }
  let(:ticket_type) { create(:ticket_type, event: event) }

  describe ".call" do
    it "records a cutoff row when tightening from nil to 18+" do
      result = described_class.call(
        ticket_type: ticket_type, previous_override: nil,
        new_override: 1, actor: actor
      )

      expect(result.changed).to be true
      cutoff = AgeRuleCutoff.find_by(
        admission_event_id: event.id,
        selling_ticket_type_id: ticket_type.id
      )
      expect(cutoff).to be_present
      expect(cutoff.previous_min_age).to eq(0)
      expect(cutoff.current_min_age).to eq(18)
      expect(cutoff.provenance).to eq("locked_edit")
    end

    it "bumps the event age_rule_version" do
      original_version = event.age_rule_version
      described_class.call(
        ticket_type: ticket_type, previous_override: nil,
        new_override: 1, actor: actor
      )
      expect(event.reload.age_rule_version).to eq(original_version + 1)
    end

    it "increments admission_manifest_generation" do
      original_gen = event.admission_manifest_generation
      described_class.call(
        ticket_type: ticket_type, previous_override: nil,
        new_override: 1, actor: actor
      )
      expect(event.reload.admission_manifest_generation).to eq(original_gen + 1)
    end

    it "creates an EventChange with age_restriction_changed type" do
      described_class.call(
        ticket_type: ticket_type, previous_override: nil,
        new_override: 1, actor: actor
      )

      change = event.event_changes.last
      expect(change.change_type).to eq("age_restriction_changed")
      expect(change.actor_user).to eq(actor)
      expect(change.urgent).to be true
      expect(change.after_data["rules"]).to be_an(Array)
      expect(change.after_data["rules"].first["min_age"]).to eq(18)
    end

    it "creates an EventNoticeDispatch per affected night" do
      described_class.call(
        ticket_type: ticket_type, previous_override: nil,
        new_override: 1, actor: actor
      )

      change = event.event_changes.last
      expect(change.notice_dispatch).to be_present
    end

    it "returns no change when previous and new override yield the same effective age" do
      event.update!(age_restriction: :twenty_one_plus)
      result = described_class.call(
        ticket_type: ticket_type, previous_override: nil,
        new_override: 1, actor: actor
      )
      expect(result.changed).to be false
    end

    it "handles 18+ → 21+ tightening" do
      result = described_class.call(
        ticket_type: ticket_type, previous_override: 1,
        new_override: 2, actor: actor
      )
      expect(result.changed).to be true

      cutoff = AgeRuleCutoff.find_by(
        admission_event_id: event.id,
        selling_ticket_type_id: ticket_type.id
      )
      expect(cutoff.previous_min_age).to eq(18)
      expect(cutoff.current_min_age).to eq(21)
    end

    context "with a pass type" do
      let(:night_a) { create(:event, :published, organizer_profile: organizer, age_restriction: :all_ages) }
      let(:night_b) { create(:event, :published, organizer_profile: organizer, age_restriction: :all_ages) }
      let(:pass_type) do
        tt = create(:ticket_type, event: event, is_pass: true)
        tt.ticket_type_included_events.create!(included_event: night_a, position: 0)
        tt.ticket_type_included_events.create!(included_event: night_b, position: 1)
        tt
      end

      it "emits one EventChange per affected admission night" do
        described_class.call(
          ticket_type: pass_type, previous_override: nil,
          new_override: 1, actor: actor
        )

        changes_a = night_a.event_changes.where(change_type: "age_restriction_changed")
        changes_b = night_b.event_changes.where(change_type: "age_restriction_changed")

        expect(changes_a.count).to eq(1)
        expect(changes_b.count).to eq(1)
        expect(changes_a.first.notice_dispatch).to be_present
        expect(changes_b.first.notice_dispatch).to be_present
      end

      it "writes cutoff rows for each night" do
        described_class.call(
          ticket_type: pass_type, previous_override: nil,
          new_override: 1, actor: actor
        )

        cutoffs = AgeRuleCutoff.where(selling_ticket_type_id: pass_type.id)
        expect(cutoffs.pluck(:admission_event_id).sort).to eq([night_a.id, night_b.id].sort)
      end

      it "bumps each admission night's version independently" do
        v_a = night_a.age_rule_version
        v_b = night_b.age_rule_version
        described_class.call(
          ticket_type: pass_type, previous_override: nil,
          new_override: 1, actor: actor
        )
        expect(night_a.reload.age_rule_version).to eq(v_a + 1)
        expect(night_b.reload.age_rule_version).to eq(v_b + 1)
      end
    end

    it "returns door warnings when doors are open" do
      event.update!(starts_at: 30.minutes.ago, ends_at: 2.hours.from_now, doors_open_at: 1.hour.ago)
      result = described_class.call(
        ticket_type: ticket_type, previous_override: nil,
        new_override: 1, actor: actor
      )
      expect(result.warnings).to include("doors_open:#{event.id}")
    end

    it "returns door warnings within 24 hours of opening" do
      event.update!(starts_at: 12.hours.from_now, ends_at: 20.hours.from_now, doors_open_at: 11.hours.from_now)
      result = described_class.call(
        ticket_type: ticket_type, previous_override: nil,
        new_override: 1, actor: actor
      )
      expect(result.warnings).to include("doors_near:#{event.id}")
    end
  end
end

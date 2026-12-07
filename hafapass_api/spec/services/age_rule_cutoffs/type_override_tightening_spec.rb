# frozen_string_literal: true

require "rails_helper"

RSpec.describe AgeRuleCutoffs::TypeOverrideTightening do
  let(:organizer) { create(:organizer_profile) }
  let(:organization) { organizer.organization }
  let(:actor) { organizer.user }
  let(:event) { create(:event, :published, organizer_profile: organizer, age_restriction: :all_ages) }
  let(:ticket_type) { create(:ticket_type, event: event) }

  describe ".effective_min_age_for" do
    it "returns max of event age and override age" do
      expect(described_class.effective_min_age_for(event, nil)).to eq(0)
      expect(described_class.effective_min_age_for(event, 1)).to eq(18)
      expect(described_class.effective_min_age_for(event, 2)).to eq(21)
    end

    it "respects event restriction when it exceeds override" do
      restricted = create(:event, :published, organizer_profile: organizer, age_restriction: :twenty_one_plus)
      expect(described_class.effective_min_age_for(restricted, 1)).to eq(21)
    end
  end

  describe ".call" do
    it "bumps version BEFORE recording cutoffs so revision matches" do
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
      expect(cutoff.revision).to eq(event.reload.age_rule_version)
      expect(cutoff.previous_min_age).to eq(0)
      expect(cutoff.current_min_age).to eq(18)
    end

    it "records cutoffs for both tightenings AND relaxations" do
      described_class.call(
        ticket_type: ticket_type, previous_override: nil,
        new_override: 1, actor: actor
      )
      described_class.call(
        ticket_type: ticket_type, previous_override: 1,
        new_override: nil, actor: actor
      )
      cutoffs = AgeRuleCutoff.where(
        admission_event_id: event.id,
        selling_ticket_type_id: ticket_type.id
      ).order(:revision)
      expect(cutoffs.size).to eq(2)
      expect(cutoffs.first.current_min_age).to eq(18)
      expect(cutoffs.last.current_min_age).to eq(0)
    end

    it "emits EventChange ONLY for tightened pairs, not relaxations" do
      described_class.call(
        ticket_type: ticket_type, previous_override: nil,
        new_override: 1, actor: actor
      )
      expect(event.event_changes.where(change_type: "age_restriction_changed").count).to eq(1)

      described_class.call(
        ticket_type: ticket_type, previous_override: 1,
        new_override: nil, actor: actor
      )
      expect(event.event_changes.where(change_type: "age_restriction_changed").count).to eq(1)
    end

    it "logs an audit entry on tightening" do
      expect {
        described_class.call(
          ticket_type: ticket_type, previous_override: nil,
          new_override: 1, actor: actor
        )
      }.to change { AuditLog.where(action: "ticket_type.age_rule_tightened").count }.by(1)
    end

    it "does not log audit on relaxation" do
      ticket_type.update!(age_restriction_override: 1)
      expect {
        described_class.call(
          ticket_type: ticket_type, previous_override: 1,
          new_override: nil, actor: actor
        )
      }.not_to change { AuditLog.where(action: "ticket_type.age_rule_tightened").count }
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

    it "creates an EventChange with correct shape" do
      described_class.call(
        ticket_type: ticket_type, previous_override: nil,
        new_override: 1, actor: actor
      )

      change = event.event_changes.last
      expect(change.change_type).to eq("age_restriction_changed")
      expect(change.urgent).to be true
      rules = change.after_data["rules"]
      expect(rules).to be_an(Array)
      expect(rules.first).to include(
        "selling_ticket_type_id" => ticket_type.id,
        "admission_event_id" => event.id,
        "min_age" => 18
      )
      expect(change.after_data).to have_key("effective_at")

      before_rules = change.before_data["rules"]
      expect(before_rules.first).to include("min_age" => 0)
    end

    it "creates EventNoticeDispatch" do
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

    it "skips cutoffs and version bumps for draft (unpublished) admission events" do
      draft_event = create(:event, organizer_profile: organizer, age_restriction: :all_ages, status: :draft)
      draft_type = create(:ticket_type, event: draft_event)
      result = described_class.call(
        ticket_type: draft_type, previous_override: nil,
        new_override: 1, actor: actor
      )
      expect(result.changed).to be true
      expect(AgeRuleCutoff.where(selling_ticket_type_id: draft_type.id).count).to eq(0)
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

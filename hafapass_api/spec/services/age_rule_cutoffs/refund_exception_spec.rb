# frozen_string_literal: true

require "rails_helper"

RSpec.describe AgeRuleCutoffs::RefundException do
  let(:organizer) { create(:organizer_profile) }
  let(:event) { create(:event, :published, organizer_profile: organizer, age_restriction: :all_ages) }
  let(:ticket_type) { create(:ticket_type, event: event) }
  let(:cutoff_time) { 1.hour.ago }

  before do
    event.update_column(:age_rule_version, 2)
    AgeRuleCutoff.create!(
      admission_event_id: event.id,
      selling_ticket_type_id: ticket_type.id,
      revision: 2,
      previous_min_age: 0,
      current_min_age: 18,
      provenance: "locked_edit",
      effective_at: cutoff_time,
      observed_at: cutoff_time
    )
  end

  describe ".qualifies?" do
    it "qualifies a pre-cutoff sale with not_collected acknowledgement" do
      order = create(:order, event: event, status: :completed,
        completed_at: cutoff_time - 1.day,
        age_acknowledgement_status: "not_collected",
        age_acknowledgement_scope: [])

      expect(described_class.qualifies?(
        order: order, ticket_type: ticket_type, admission_event: event
      )).to be true
    end

    it "disqualifies when buyer acknowledged the SAME min_age as the tightening" do
      order = create(:order, event: event, status: :completed,
        completed_at: cutoff_time - 1.day,
        age_acknowledgement_status: "acknowledged",
        age_acknowledged_at: cutoff_time - 1.day,
        age_acknowledgement_scope: [
          { "selling_ticket_type_id" => ticket_type.id,
            "admission_event_id" => event.id,
            "min_age" => 18, "rule_version" => 2 }
        ])

      expect(described_class.qualifies?(
        order: order, ticket_type: ticket_type, admission_event: event
      )).to be false
    end

    it "qualifies when buyer acknowledged a LOWER min_age before a second tightening" do
      event.update_column(:age_rule_version, 3)
      AgeRuleCutoff.create!(
        admission_event_id: event.id,
        selling_ticket_type_id: ticket_type.id,
        revision: 3,
        previous_min_age: 18,
        current_min_age: 21,
        provenance: "locked_edit",
        effective_at: 30.minutes.ago,
        observed_at: 30.minutes.ago
      )

      order = create(:order, event: event, status: :completed,
        completed_at: cutoff_time - 1.day,
        age_acknowledgement_status: "acknowledged",
        age_acknowledged_at: cutoff_time - 1.day,
        age_acknowledgement_scope: [
          { "selling_ticket_type_id" => ticket_type.id,
            "admission_event_id" => event.id,
            "min_age" => 18, "rule_version" => 2 }
        ])

      expect(described_class.qualifies?(
        order: order, ticket_type: ticket_type, admission_event: event,
        denial_rule_version: 3
      )).to be true
    end

    it "disqualifies a post-cutoff sale" do
      order = create(:order, event: event, status: :completed,
        completed_at: cutoff_time + 1.minute,
        age_acknowledgement_status: "not_collected",
        age_acknowledgement_scope: [])

      expect(described_class.qualifies?(
        order: order, ticket_type: ticket_type, admission_event: event
      )).to be false
    end

    it "qualifies a pre-cutoff exempt sale" do
      order = create(:order, event: event, status: :completed,
        completed_at: cutoff_time - 1.day,
        age_acknowledgement_status: "exempt",
        age_acknowledgement_scope: [])

      expect(described_class.qualifies?(
        order: order, ticket_type: ticket_type, admission_event: event
      )).to be true
    end

    it "disqualifies when no tightening cutoff exists" do
      AgeRuleCutoff.destroy_all
      order = create(:order, event: event, status: :completed,
        completed_at: 1.day.ago,
        age_acknowledgement_status: "not_collected",
        age_acknowledgement_scope: [])

      expect(described_class.qualifies?(
        order: order, ticket_type: ticket_type, admission_event: event
      )).to be false
    end

    context "with consecutive tightenings (all_ages → 18+ → 21+)" do
      let(:second_cutoff) { 30.minutes.ago }

      before do
        event.update_column(:age_rule_version, 3)
        AgeRuleCutoff.create!(
          admission_event_id: event.id,
          selling_ticket_type_id: ticket_type.id,
          revision: 3,
          previous_min_age: 18,
          current_min_age: 21,
          provenance: "locked_edit",
          effective_at: second_cutoff,
          observed_at: second_cutoff
        )
      end

      it "qualifies a sale between T1 and T2 for a 21+ denial" do
        order = create(:order, event: event, status: :completed,
          completed_at: cutoff_time + 10.minutes,
          age_acknowledgement_status: "not_collected",
          age_acknowledgement_scope: [])

        expect(described_class.qualifies?(
          order: order, ticket_type: ticket_type, admission_event: event,
          denial_rule_version: 3
        )).to be true
      end

      it "qualifies a sale before T1 for a 21+ denial" do
        order = create(:order, event: event, status: :completed,
          completed_at: cutoff_time - 1.day,
          age_acknowledgement_status: "not_collected",
          age_acknowledgement_scope: [])

        expect(described_class.qualifies?(
          order: order, ticket_type: ticket_type, admission_event: event,
          denial_rule_version: 3
        )).to be true
      end
    end

    context "mixed-night pass" do
      let(:night_a) { create(:event, :published, organizer_profile: organizer) }
      let(:night_b) { create(:event, :published, organizer_profile: organizer) }
      let(:pass_type) { create(:ticket_type, event: event, is_pass: true) }

      before do
        pass_type.ticket_type_included_events.create!(included_event: night_a, position: 0)
        pass_type.ticket_type_included_events.create!(included_event: night_b, position: 1)
        night_a.update_column(:age_rule_version, 2)
      end

      it "qualifies for the tightened night even when another night was acknowledged" do
        AgeRuleCutoff.create!(
          admission_event_id: night_a.id,
          selling_ticket_type_id: pass_type.id,
          revision: 2,
          previous_min_age: 0,
          current_min_age: 18,
          provenance: "locked_edit",
          effective_at: cutoff_time,
          observed_at: cutoff_time
        )

        order = create(:order, event: event, status: :completed,
          completed_at: cutoff_time - 1.day,
          age_acknowledgement_status: "acknowledged",
          age_acknowledged_at: cutoff_time - 1.day,
          age_acknowledgement_scope: [
            { "selling_ticket_type_id" => pass_type.id,
              "admission_event_id" => night_b.id,
              "min_age" => 18, "rule_version" => 1 }
          ])

        expect(described_class.qualifies?(
          order: order, ticket_type: pass_type, admission_event: night_a
        )).to be true
      end
    end

    it "disqualifies an exempt sell-only sale AFTER the cutoff" do
      order = create(:order, event: event, status: :completed,
        completed_at: cutoff_time + 1.minute,
        age_acknowledgement_status: "exempt",
        age_acknowledgement_scope: [])

      expect(described_class.qualifies?(
        order: order, ticket_type: ticket_type, admission_event: event
      )).to be false
    end
  end
end

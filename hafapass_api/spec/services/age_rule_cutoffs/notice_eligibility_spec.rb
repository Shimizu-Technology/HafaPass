# frozen_string_literal: true

require "rails_helper"

RSpec.describe AgeRuleCutoffs::NoticeEligibility do
  let(:organizer) { create(:organizer_profile) }
  let(:event) { create(:event, :published, organizer_profile: organizer, age_restriction: :all_ages) }
  let(:ticket_type) { create(:ticket_type, event: event) }
  let(:order) { create(:order, event: event, status: :completed) }

  def create_change(admission_event: event, selling_type_ids: [ticket_type.id])
    rules = selling_type_ids.map do |id|
      { "selling_ticket_type_id" => id, "admission_event_id" => admission_event.id,
        "min_age" => 18, "rule_version" => 2 }
    end
    admission_event.event_changes.create!(
      actor_user: organizer.user,
      change_type: "age_restriction_changed",
      reason: "test",
      urgent: true,
      before_data: { "rules" => rules.map { |r| r.merge("min_age" => 0, "rule_version" => 1) } },
      after_data: { "rules" => rules, "effective_at" => Time.current.iso8601 },
      occurred_at: Time.current
    )
  end

  describe ".eligible?" do
    it "returns true for a direct ticket holder on the affected type/night" do
      ticket = create(:ticket, event: event, ticket_type: ticket_type, order: order, status: :issued)
      change = create_change
      delivery = build_delivery(order: order, ticket: ticket, change: change)

      expect(described_class.eligible?(delivery, change)).to be true
    end

    it "returns false for a ticket on a different type" do
      other_type = create(:ticket_type, event: event)
      ticket = create(:ticket, event: event, ticket_type: other_type, order: order, status: :issued)
      change = create_change
      delivery = build_delivery(order: order, ticket: ticket, change: change)

      expect(described_class.eligible?(delivery, change)).to be false
    end

    it "returns false for a cancelled ticket" do
      ticket = create(:ticket, event: event, ticket_type: ticket_type, order: order,
        status: :cancelled, cancelled_at: Time.current)
      change = create_change
      delivery = build_delivery(order: order, ticket: ticket, change: change)

      expect(described_class.eligible?(delivery, change)).to be false
    end

    context "with a pass type" do
      let(:night) { create(:event, :published, organizer_profile: organizer) }
      let(:pass_type) { create(:ticket_type, event: event, is_pass: true) }
      let(:parent_ticket) { create(:ticket, event: event, ticket_type: pass_type, order: order, status: :issued) }

      before do
        pass_type.ticket_type_included_events.create!(included_event: night, position: 0)
      end

      it "returns true for a pass child on the affected night" do
        child = create(:ticket, event: night, ticket_type: pass_type, order: order,
          status: :issued, parent_ticket: parent_ticket)
        change = create_change(admission_event: night, selling_type_ids: [pass_type.id])
        delivery = build_delivery(order: order, ticket: child, change: change)

        expect(described_class.eligible?(delivery, change)).to be true
      end

      it "returns false for a child on a different night" do
        other_night = create(:event, :published, organizer_profile: organizer)
        child = create(:ticket, event: other_night, ticket_type: pass_type, order: order,
          status: :issued, parent_ticket: parent_ticket)
        change = create_change(admission_event: night, selling_type_ids: [pass_type.id])
        delivery = build_delivery(order: order, ticket: child, change: change)

        expect(described_class.eligible?(delivery, change)).to be false
      end
    end

    it "returns true for a buyer-level delivery with an affected ticket" do
      create(:ticket, event: event, ticket_type: ticket_type, order: order, status: :issued)
      change = create_change
      delivery = build_delivery(order: order, ticket: nil, change: change)

      expect(described_class.eligible?(delivery, change)).to be true
    end

    it "returns false for a buyer with no affected tickets" do
      other_type = create(:ticket_type, event: event)
      create(:ticket, event: event, ticket_type: other_type, order: order, status: :issued)
      change = create_change
      delivery = build_delivery(order: order, ticket: nil, change: change)

      expect(described_class.eligible?(delivery, change)).to be false
    end
  end

  private

  def build_delivery(order:, ticket:, change:)
    MessageDelivery.new(
      order: order,
      ticket: ticket,
      event: change.event,
      recipient: "test@example.com",
      template: ticket ? "age_restriction_notice" : "age_restriction_notice",
      metadata: { "event_change_id" => change.id, "audience" => ticket ? "holder" : "buyer" },
      status: :queued
    )
  end
end

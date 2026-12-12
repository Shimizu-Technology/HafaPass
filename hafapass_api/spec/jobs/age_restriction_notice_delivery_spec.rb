# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Age restriction notice delivery end-to-end" do
  let(:organizer) { create(:organizer_profile) }
  let(:event) { create(:event, :published, organizer_profile: organizer, age_restriction: :all_ages) }
  let(:ticket_type) { create(:ticket_type, event: event) }
  let(:order) { create(:order, event: event, status: :completed, buyer_email: "buyer@example.com") }

  def create_age_change(admission_event: event, selling_type_ids: [ticket_type.id])
    rules = selling_type_ids.map do |id|
      { "selling_ticket_type_id" => id, "admission_event_id" => admission_event.id,
        "min_age" => 18, "rule_version" => 2 }
    end
    admission_event.event_changes.create!(
      actor_user: organizer.user,
      change_type: "age_restriction_changed",
      reason: "test tightening",
      urgent: true,
      before_data: { "rules" => rules.map { |r| r.merge("min_age" => 0, "rule_version" => 1) } },
      after_data: { "rules" => rules, "effective_at" => Time.current.iso8601 },
      occurred_at: Time.current
    )
  end

  describe "age_restriction_notice template" do
    it "renders without error for a direct ticket holder" do
      ticket = create(:ticket, event: event, ticket_type: ticket_type, order: order, status: :issued,
        attendee_email: "holder@example.com", holder_email: "holder@example.com")
      change = create_age_change

      delivery = MessageDelivery.create!(
        event: event, order: order, ticket: ticket,
        template: "age_restriction_notice",
        recipient: "holder@example.com",
        metadata: { "event_change_id" => change.id, "audience" => "holder" },
        status: :queued
      )

      expect { MessageDeliveryJob.perform_now(delivery.id) }.not_to raise_error
    end

    it "cancels delivery when ticket is on a different selling type" do
      other_type = create(:ticket_type, event: event)
      ticket = create(:ticket, event: event, ticket_type: other_type, order: order, status: :issued,
        attendee_email: "wrong@example.com", holder_email: "wrong@example.com")
      change = create_age_change

      delivery = MessageDelivery.create!(
        event: event, order: order, ticket: ticket,
        template: "age_restriction_notice",
        recipient: "wrong@example.com",
        metadata: { "event_change_id" => change.id, "audience" => "holder" },
        status: :queued
      )

      MessageDeliveryJob.perform_now(delivery.id)
      expect(delivery.reload.status).to eq("cancelled")
    end

    it "cancels delivery on retry when ticket has been cancelled" do
      ticket = create(:ticket, event: event, ticket_type: ticket_type, order: order, status: :issued,
        attendee_email: "holder@example.com", holder_email: "holder@example.com")
      change = create_age_change

      delivery = MessageDelivery.create!(
        event: event, order: order, ticket: ticket,
        template: "age_restriction_notice",
        recipient: "holder@example.com",
        metadata: { "event_change_id" => change.id, "audience" => "holder" },
        status: :queued
      )

      ticket.update!(status: :cancelled, cancelled_at: Time.current)
      MessageDeliveryJob.perform_now(delivery.id)
      expect(delivery.reload.status).to eq("cancelled")
    end
  end

  describe "pass_age_restriction_notice template" do
    let(:night) { create(:event, :published, organizer_profile: organizer, age_restriction: :all_ages) }
    let(:pass_type) { create(:ticket_type, event: event, is_pass: true) }
    let(:parent_ticket) { create(:ticket, event: event, ticket_type: pass_type, order: order, status: :issued) }

    before do
      pass_type.ticket_type_included_events.create!(included_event: night, position: 0)
    end

    it "renders for a pass child on the affected night" do
      child = create(:ticket, event: night, ticket_type: pass_type, order: order,
        status: :issued, parent_ticket: parent_ticket,
        attendee_email: "passholder@example.com", holder_email: "passholder@example.com")
      change = create_age_change(admission_event: night, selling_type_ids: [pass_type.id])

      delivery = MessageDelivery.create!(
        event: night, order: order, ticket: child,
        template: "pass_age_restriction_notice",
        recipient: "passholder@example.com",
        metadata: { "event_change_id" => change.id, "audience" => "pass_holder", "pass_event_id" => event.id },
        status: :queued
      )

      expect { MessageDeliveryJob.perform_now(delivery.id) }.not_to raise_error
    end

    it "rejects a pass child from a different selling type on the same night" do
      other_pass = create(:ticket_type, event: event, is_pass: true)
      other_pass.ticket_type_included_events.create!(included_event: night, position: 0)
      other_parent = create(:ticket, event: event, ticket_type: other_pass, order: order, status: :issued)
      child = create(:ticket, event: night, ticket_type: other_pass, order: order,
        status: :issued, parent_ticket: other_parent,
        attendee_email: "other@example.com", holder_email: "other@example.com")

      change = create_age_change(admission_event: night, selling_type_ids: [pass_type.id])

      delivery = MessageDelivery.create!(
        event: night, order: order, ticket: child,
        template: "pass_age_restriction_notice",
        recipient: "other@example.com",
        metadata: { "event_change_id" => change.id, "audience" => "pass_holder", "pass_event_id" => event.id },
        status: :queued
      )

      MessageDeliveryJob.perform_now(delivery.id)
      expect(delivery.reload.status).to eq("cancelled")
    end
  end
end

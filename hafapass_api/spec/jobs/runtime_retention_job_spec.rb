# frozen_string_literal: true

require "rails_helper"

RSpec.describe RuntimeRetentionJob do
  it "deletes old queue entries while retaining active waiters, admissions, and orders" do
    order = create(:order)
    room = CheckoutWaitingRoom.create!(event: order.event)
    entries = room.current_entries
    stale = entries.create!(visitor_digest: "a", created_at: 8.days.ago)
    completed = entries.create!(visitor_digest: "b", created_at: 9.days.ago, admitted_at: 9.days.ago,
      expires_at: 8.days.ago, consumed_at: 9.days.ago, order: order)
    waiting = entries.create!(visitor_digest: "c", created_at: 8.days.ago, last_seen_at: Time.current)
    admitted = entries.create!(visitor_digest: "d", created_at: 8.days.ago, admitted_at: Time.current, expires_at: 15.minutes.from_now)

    described_class.perform_now

    expect(entries.where(id: [stale.id, completed.id])).to be_empty
    expect(entries.ids).to contain_exactly(waiting.id, admitted.id)
    expect(order.reload).to be_persisted
  end

  it "sweeps expired prompts and respects event holds" do
    event = create(:event, :published)
    order = create(:order, event: event)
    first = create(:ticket, event: event, order: order, ticket_type: create(:ticket_type, event: event))
    second = create(:ticket)
    first_device = create(:scanner_device, event: event, organization: event.organization)
    second_device = create(:scanner_device, event: second.event, organization: second.event.organization)
    attrs = { min_age: 18, rule_version: 1, service_day: Time.zone.today }
    stale = DoorIdPrompt.create!(**attrs, event: event, ticket: first, scanner_device: first_device,
      credential_hash: "a" * 64, issued_at: 15.minutes.ago, expires_at: 7.minutes.ago)
    active = DoorIdPrompt.create!(**attrs, event: event, ticket: first, scanner_device: first_device,
      credential_hash: "b" * 64, issued_at: Time.current, expires_at: 8.minutes.from_now)
    held = DoorIdPrompt.create!(**attrs, event: second.event, ticket: second, scanner_device: second_device,
      credential_hash: "a" * 64, issued_at: 15.minutes.ago, expires_at: 7.minutes.ago)
    LegalHold.place!(scope_type: "event", scope_value: second.event_id, reason: "Retain gate journal evidence",
      actor: create(:user, :admin))

    described_class.perform_now

    expect(DoorIdPrompt.exists?(stale.id)).to be(false)
    expect(DoorIdPrompt.ids).to contain_exactly(active.id, held.id)
  end

  it "preserves consumed proof and expired prompts held for the transferred holder or scanning staff" do
    holder = create(:user)
    ticket = create(:ticket, holder_user: holder, holder_email: holder.email)
    event = ticket.event
    protected_staff = create(:user)
    held_device = create(:scanner_device, event: event, organization: event.organization, user: protected_staff)
    device = create(:scanner_device, event: event, organization: event.organization)
    staff_ticket = create(:ticket, event: event, order: ticket.order, ticket_type: ticket.ticket_type)
    attributes = { event: event, min_age: 18, rule_version: 1, service_day: Time.zone.today,
      issued_at: 15.minutes.ago, expires_at: 7.minutes.ago }
    holder_prompt = DoorIdPrompt.create!(**attributes, scanner_device: device, ticket: ticket, credential_hash: "a" * 64)
    staff_prompt = DoorIdPrompt.create!(**attributes, scanner_device: held_device, ticket: staff_ticket, credential_hash: "b" * 64)
    consumed_actor = create(:user)
    action = AdmissionAction.create!(event: event, organization: event.organization, ticket: staff_ticket,
      scanner_device: device, actor_user: consumed_actor, action_uuid: SecureRandom.uuid, kind: :admit, source: :online,
      result: :accepted, reason_code: "admitted", manifest_version: 1, sequence: 1,
      occurred_at: 12.minutes.ago, received_at: 12.minutes.ago, occupancy_day: Time.zone.today,
      credential_hash: "c" * 64, id_check_outcome: "legacy_verify", id_check_min_age: 18,
      id_check_rule_version: 1, id_check_service_day: Time.zone.today)
    consumed = DoorIdPrompt.create!(**attributes, scanner_device: device, ticket: staff_ticket, credential_hash: "c" * 64,
      admission_action: action, consumed_at: action.received_at)
    admin = create(:user, :admin)
    holds = [holder, protected_staff, consumed_actor].map do |user|
      LegalHold.place!(scope_type: "user", scope_value: user.id, reason: "Retain synthetic door evidence", actor: admin)
    end

    described_class.perform_now
    expect(DoorIdPrompt.ids).to contain_exactly(holder_prompt.id, staff_prompt.id, consumed.id)
    expect(DataRetention.held?(action)).to be(true)

    holds.each { |hold| hold.release!(actor: admin) }
    described_class.perform_now
    expect(DoorIdPrompt.sole.admission_action).to eq(action)
  end
end

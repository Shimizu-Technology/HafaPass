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
end

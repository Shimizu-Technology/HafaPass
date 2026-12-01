# frozen_string_literal: true

require "rails_helper"

RSpec.describe RetireStaleWaitingRoomEntriesJob do
  include ActiveSupport::Testing::TimeHelpers

  let(:event) { create(:event, :published, checkout_waiting_room_enabled: true, starts_at: 4.days.from_now) }
  let(:room) { CheckoutWaitingRoom.create!(event: event, admissions_per_second: 3, next_admission_at: 30.minutes.from_now) }

  def add_entry(visitor, last_seen_at:, admitted_at: nil, expires_at: nil)
    room.current_entries.create!(
      visitor_digest: Digest::SHA256.hexdigest(visitor.to_s(16).rjust(64, "0")),
      ip_digest: "net-1",
      last_seen_at: last_seen_at,
      admitted_at: admitted_at,
      expires_at: expires_at
    )
  end

  it "serializes runs with Solid Queue limits_concurrency" do
    expect(described_class.concurrency_limit).to eq(1)
    expect(described_class.concurrency_group).to eq("RetireStaleWaitingRoomEntriesJob")
    expect(described_class.new.concurrency_key).to eq(described_class.new(Time.current).concurrency_key)
  end

  it "retires only waiting entries unseen past return grace and refreshes the position frontiers" do
    stub_const("CheckoutWaitingRooms::Queue::POSITION_SCAN_LIMIT", 2)
    stub_const("CheckoutWaitingRooms::Queue::POSITION_FRONTIER_DEPTHS", [2, 5])
    freeze_time do
      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with("HAFAPASS_WAITING_ROOM_RETURN_GRACE_SECONDS").and_return("120")

      stale_a = add_entry(1, last_seen_at: 121.seconds.ago)
      stale_b = add_entry(2, last_seen_at: 200.seconds.ago)
      within_grace = add_entry(3, last_seen_at: 90.seconds.ago)
      active = add_entry(4, last_seen_at: 10.seconds.ago)
      admitted = add_entry(5, last_seen_at: 300.seconds.ago, admitted_at: 2.minutes.ago, expires_at: 10.minutes.from_now)
      room.update!(position_frontier_id: stale_b.id, position_frontiers: { "2" => stale_b.id })

      disabled_event = create(:event, :published, checkout_waiting_room_enabled: false)
      disabled_room = CheckoutWaitingRoom.create!(event: disabled_event, admissions_per_second: 3)
      disabled_stale = disabled_room.current_entries.create!(
        visitor_digest: Digest::SHA256.hexdigest("f" * 64),
        ip_digest: "net-2",
        last_seen_at: 300.seconds.ago
      )

      ended_event = create(:event, :published, checkout_waiting_room_enabled: true,
        starts_at: 4.hours.ago, ends_at: 1.hour.ago)
      ended_room = CheckoutWaitingRoom.create!(event: ended_event, admissions_per_second: 3)
      ended_stale = ended_room.current_entries.create!(
        visitor_digest: Digest::SHA256.hexdigest("e" * 64),
        ip_digest: "net-3",
        last_seen_at: 300.seconds.ago
      )

      completed_event = create(:event, :completed, checkout_waiting_room_enabled: true,
        starts_at: 2.days.from_now, ends_at: 2.days.from_now + 3.hours)
      completed_room = CheckoutWaitingRoom.create!(event: completed_event, admissions_per_second: 3)
      completed_stale = completed_room.current_entries.create!(
        visitor_digest: Digest::SHA256.hexdigest("d" * 64),
        ip_digest: "net-4",
        last_seen_at: 300.seconds.ago
      )

      described_class.perform_now

      expect(stale_a.reload.retired_at).to eq(Time.current)
      expect(stale_b.reload.retired_at).to eq(Time.current)
      expect(within_grace.reload.retired_at).to be_nil
      expect(active.reload.retired_at).to be_nil
      expect(admitted.reload.retired_at).to be_nil
      expect(disabled_stale.reload.retired_at).to be_nil
      expect(ended_stale.reload.retired_at).to be_nil
      expect(completed_stale.reload.retired_at).to be_nil
      expect(room.reload.position_frontier_id).to eq(active.id)
      expect(room.position_frontiers).to eq("2" => active.id)

      # Active buyer behind the retired stale entries now gets an exact position.
      queue = CheckoutWaitingRooms::Queue.new(event: event, visitor_id: 4.to_s(16).rjust(64, "0"), ip_digest: "net-1")
      expect(queue.status).to include(status: "waiting", position: 1)

      # Retired buyer still gets place_lost: true on GET.
      stale_queue = CheckoutWaitingRooms::Queue.new(event: event, visitor_id: 1.to_s(16).rjust(64, "0"), ip_digest: "net-1")
      expect(stale_queue.status).to include(status: "rejoin", place_lost: true)
    end
  end
end

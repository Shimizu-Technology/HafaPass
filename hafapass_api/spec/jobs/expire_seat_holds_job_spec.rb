require "rails_helper"

RSpec.describe ExpireSeatHoldsJob do
  it "expires an abandoned active session without touching consumed history" do
    configuration = create(:event_seating_configuration)
    active = configuration.seat_hold_sessions.create!(
      token_digest: Digest::SHA256.hexdigest("active-token"),
      expires_at: 1.minute.ago
    )
    consumed = configuration.seat_hold_sessions.create!(
      token_digest: Digest::SHA256.hexdigest("consumed-token"),
      status: :consumed,
      consumed_at: 1.hour.ago,
      expires_at: 1.minute.ago
    )

    described_class.perform_now(Time.current)

    expect(active.reload).to be_status_expired
    expect(consumed.reload).to be_status_consumed
  end

  it "leaves a session claimed by a pending order to the budgeted order expiry" do
    configuration = create(:event_seating_configuration)
    order = create(:order, event: configuration.event, status: :pending, expires_at: 1.minute.ago)
    claimed = configuration.seat_hold_sessions.create!(
      token_digest: Digest::SHA256.hexdigest("claimed-token"),
      status: :claimed,
      order: order,
      expires_at: 1.minute.ago
    )
    allow(Commerce::OrderLifecycle).to receive(:expire!)

    described_class.perform_now(Time.current)

    expect(Commerce::OrderLifecycle).not_to have_received(:expire!)
    expect(claimed.reload).to be_status_claimed
  end

  it "releases sessions and seat holds left claimed by a missing or finished order so the seats can be held again" do
    configuration = create(:event_seating_configuration)
    sessions = %i[expired cancelled completed].to_h do |status|
      order = create(:order, event: configuration.event, status: status, expires_at: 1.minute.ago)
      [status, configuration.seat_hold_sessions.create!(token_digest: Digest::SHA256.hexdigest("claimed-#{status}"),
        status: :claimed, order: order, expires_at: 1.minute.ago)]
    end
    sessions[:orphan] = configuration.seat_hold_sessions.create!(token_digest: Digest::SHA256.hexdigest("claimed-orphan"),
      status: :claimed, expires_at: 1.minute.ago)
    seats = sessions.transform_values do |session|
      seat = create(:event_seat, event_seating_configuration: configuration)
      session.seat_holds.create!(event_seat: seat, status: :claimed, unit_price_cents: 2500)
      seat
    end
    allow(Rails.logger).to receive(:warn).and_call_original

    expect { described_class.perform_now(Time.current) }.not_to raise_error

    expect(sessions.values.map { |session| session.reload.status }).to all(eq("expired"))
    expect(SeatHold.where(event_seat: seats.values, status: %i[active claimed])).not_to exist
    # The completed order's leftover hold no longer blocks a new hold on its seat.
    fresh = configuration.seat_hold_sessions.create!(token_digest: Digest::SHA256.hexdigest("fresh"), expires_at: 5.minutes.from_now)
    expect { fresh.seat_holds.create!(event_seat: seats[:completed], status: :active, unit_price_cents: 2500) }.not_to raise_error
    expect(Rails.logger).to have_received(:warn).with(a_string_including('"event":"seat_hold_claimed_by_finished_order"'))
  end
end

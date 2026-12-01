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

  it "releases a session left claimed by an expired or missing order, and never one claimed by a completed sale" do
    configuration = create(:event_seating_configuration)
    sessions = { expired: :expired, cancelled: :cancelled, completed: :completed }.to_h do |name, status|
      order = create(:order, event: configuration.event, status: status, expires_at: 1.minute.ago)
      [name, configuration.seat_hold_sessions.create!(token_digest: Digest::SHA256.hexdigest("claimed-#{name}"),
        status: :claimed, order: order, expires_at: 1.minute.ago)]
    end
    orphan = configuration.seat_hold_sessions.create!(token_digest: Digest::SHA256.hexdigest("claimed-orphan"),
      status: :claimed, expires_at: 1.minute.ago)
    allow(Rails.logger).to receive(:warn).and_call_original

    expect { described_class.perform_now(Time.current) }.not_to raise_error

    expect(sessions[:expired].reload).to be_status_expired
    expect(sessions[:cancelled].reload).to be_status_expired
    expect(orphan.reload).to be_status_expired
    expect(sessions[:completed].reload).to be_status_claimed
    expect(Rails.logger).to have_received(:warn).with(a_string_including('"event":"seat_hold_claimed_by_finished_order"'))
  end
end

# frozen_string_literal: true

require "rails_helper"

# Card sales on the organizer's own terminal (BOH Clover, order payment method
# door_card) are settled to the organizer by their processor. HåfaPass never
# holds that money, so it must never be payable, transferred, or shown as
# still to come, exactly like door cash.
RSpec.describe "Organizer-terminal card custody" do
  let(:profile) { create(:organizer_profile, :verified) }
  let(:actor) { profile.user }
  let(:event) { create(:event, :published, organizer_profile: profile, starts_at: 2.hours.ago, ends_at: 1.hour.ago) }
  let(:ticket_type) { create(:ticket_type, event: event, price_cents: 1700, quantity_available: 10) }

  def terminal_sale!
    order = create(:order, event: event, source: "box_office", payment_method: "door_card", subtotal_cents: 1700,
      service_fee_cents: 0, total_cents: 1700)
    create(:order_item, order: order, ticket_type: ticket_type, unit_price_cents: 1700, subtotal_cents: 1700, fee_cents: 0,
      organizer_proceeds_cents: 1700)
    create(:payment, :succeeded, order: order, provider: "boh_clover", amount_cents: 1700, provider_environment: nil)
    order
  end

  it "never pays out a $17 own-terminal sale and says nothing is still to come" do
    terminal_sale!

    attributes = Settlements::Calculator.call(event).attributes
    expect(attributes).to include(organizer_proceeds_cents: 1700, adjustment_cents: -1700, payable_cents: 0)
    expect(Commerce::LedgerTotals.call(event.orders)).to include(organizer_proceeds_cents: 1700, payout_ready_cents: 0)

    statement = PayoutStatement.call(event: event)
    terminal = statement[:sections].flat_map { |section| section[:lines] }.find { |line| line[:label] == "Card sales on your own terminal" }
    expect(terminal).to include(amount_cents: -1700)
    expect(statement[:totals]).to include(organizer_terminal_cents: 1700, net_proceeds_cents: 0, still_to_come_cents: 0)
    expect(statement[:reconciles]).to be(true)

    summary = EventNightSummary.call(event: event, amounts: true, counts: true)
    expect(summary[:payout]).to include(organizer_terminal_cents: 1700, hafapass_holds_cents: 0, still_to_come_cents: 0)
    expect(summary[:reconciles]).to be(true)

    event.update!(status: :completed)
    settlement = Settlements::Finalizer.call(event: event, actor: actor)
    create(:connected_account, organization: event.organization)
    expect(OrganizationPayoutBalance.available_cents(event.organization)).to eq(0)
    expect { PayoutCreator.call(settlement: settlement, actor: actor, idempotency_key: "terminal-only") }
      .to raise_error(PayoutCreator::PayoutError, "Payout amount must be positive")
  end

  it "transfers only the online card money when an event has both" do
    terminal_sale!
    online = create(:order, event: event, subtotal_cents: 10_000, service_fee_cents: 0, total_cents: 10_000)
    create(:order_item, order: online, unit_price_cents: 10_000, subtotal_cents: 10_000, fee_cents: 0, organizer_proceeds_cents: 10_000)
    create(:payment, :succeeded, order: online, provider_environment: "simulate", provider_payment_id: "sim_pi_online",
      provider_payload: { simulated: true })

    expect(PayoutStatement.call(event: event)[:totals]).to include(organizer_terminal_cents: 1700, net_proceeds_cents: 10_000)
    event.update!(status: :completed)
    settlement = Settlements::Finalizer.call(event: event, actor: actor)
    create(:connected_account, organization: event.organization)
    payout = PayoutCreator.call(settlement: settlement, actor: actor, idempotency_key: "online-only")
    expect(payout.amount_cents).to eq(10_000)
  end
end

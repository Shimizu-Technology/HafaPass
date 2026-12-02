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

  def terminal_sale!(cents = 1700)
    order = create(:order, event: event, source: "box_office", payment_method: "door_card", subtotal_cents: cents,
      service_fee_cents: 0, total_cents: cents)
    create(:order_item, order: order, ticket_type: ticket_type, unit_price_cents: cents, subtotal_cents: cents, fee_cents: 0,
      organizer_proceeds_cents: cents)
    create(:payment, :succeeded, order: order, provider: "boh_clover", amount_cents: cents, provider_environment: nil)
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

  def online_sale!(target, cents)
    order = create(:order, event: target, subtotal_cents: cents, service_fee_cents: 0, total_cents: cents)
    create(:order_item, order: order, unit_price_cents: cents, subtotal_cents: cents, fee_cents: 0, organizer_proceeds_cents: cents)
    create(:payment, :succeeded, order: order, provider_environment: "simulate", provider_payment_id: "sim_pi_#{SecureRandom.hex(4)}",
      provider_payload: { simulated: true }, amount_cents: cents)
    order
  end

  it "keeps a pending own-terminal refund on a cancelled, paid-out event from reducing another event's payout" do
    organization = event.organization
    admin = create(:user, :admin)
    other = create(:event, :published, organizer_profile: profile, organization: organization,
      starts_at: 2.hours.ago, ends_at: 1.hour.ago)
    online_sale!(other, 10_000)
    other.update!(status: :completed)
    Settlements::Finalizer.call(event: other, actor: actor)

    # Event A: $30 online (paid out) and a $40 sale on the organizer's Clover.
    online_sale!(event, 3000)
    clover = terminal_sale!(4000)
    event.update!(status: :completed)
    settlement = Settlements::Finalizer.call(event: event, actor: actor)
    account = create(:connected_account, organization: organization)
    create(:payout, connected_account: account, settlement: settlement, event: event, organization: organization,
      provider: "manual", status: :paid, paid_at: Time.current, amount_cents: 3000, withheld_cents: 0, carried_withholding_cents: 0)
    event.update_columns(status: Event.statuses[:cancelled])
    run = event.create_event_cancellation_refund_run!(started_by: admin)
    item = run.items.create!(order: clover, status: :needs_manual, amount_cents: 4000)

    # The buyer refund is still tracked for the organizer's terminal...
    row = RefundReconciliationQueue.new(event_id: event.id).entries.find { |entry| entry[:type] == "cancellation" }
    expect(row).to include(id: item.id, amount_cents: 4000)
    # ...but it is not HåfaPass money, so event B's $100 stays available.
    expect(RefundReconciliationQueue.recovery_amount_for_event(event)).to eq(0)
    expect(OrganizationPayoutBalance.available_cents(organization)).to eq(10_000)
  end

  it "keeps a pending door-cash return on a cancelled, paid-out event from reducing another event's payout" do
    organization = event.organization
    admin = create(:user, :admin)
    # Event A: $100 online, paid out, then $30 refunded by card: a $30 deficit.
    online = online_sale!(event, 10_000)
    event.update!(status: :completed)
    settlement = Settlements::Finalizer.call(event: event, actor: actor)
    account = create(:connected_account, organization: organization)
    create(:payout, connected_account: account, settlement: settlement, event: event, organization: organization,
      provider: "manual", status: :paid, paid_at: Time.current, amount_cents: 10_000, withheld_cents: 0, carried_withholding_cents: 0)
    refund = create(:refund, order: online, payment: online.payments.sole, amount_cents: 3000, status: :succeeded, succeeded_at: Time.current)
    create(:refund_item, refund: refund, order_item: online.order_items.sole, amount_cents: 3000, organizer_proceeds_cents: 3000, quantity: 0)
    online.update_columns(status: Order.statuses[:partially_refunded])
    # A $40 door-cash sale on A, cancelled with the cash still to hand back.
    cash = create(:order, event: event, source: "box_office", payment_method: "door_cash", subtotal_cents: 4000,
      service_fee_cents: 0, total_cents: 4000)
    create(:order_item, order: cash, ticket_type: ticket_type, unit_price_cents: 4000, subtotal_cents: 4000, fee_cents: 0,
      organizer_proceeds_cents: 4000)
    create(:payment, :succeeded, order: cash, provider: "door_cash", amount_cents: 4000, provider_environment: nil)
    event.update_columns(status: Event.statuses[:cancelled])
    run = event.create_event_cancellation_refund_run!(started_by: admin)
    item = run.items.create!(order: cash, status: :needs_manual, amount_cents: 4000)

    # Event B: $130 payable.
    other = create(:event, :published, organizer_profile: profile, organization: organization, starts_at: 2.hours.ago, ends_at: 1.hour.ago)
    online_sale!(other, 13_000)
    other.update!(status: :completed)
    Settlements::Finalizer.call(event: other, actor: actor)

    expect(RefundReconciliationQueue.new(event_id: event.id).entries.find { |entry| entry[:type] == "cancellation" })
      .to include(id: item.id, amount_cents: 4000)
    expect(RefundReconciliationQueue.recovery_amount_for_event(event)).to eq(0)
    expect(OrganizationPayoutBalance.available_cents(organization)).to eq(10_000)
  end

  it "offsets a returned own-terminal sale with an organizer_card_return in the calculator, statement and summary" do
    allow(EmailService).to receive(:send_refund_notification_async)
    order = terminal_sale!(1700)
    partial = Commerce::RefundCreator.call(order: order, amount_cents: 700, reason: "Wrong price on the terminal",
      requested_by: actor, idempotency_key: "terminal-partial",
      manual_card_return: { reference: "Clover refund 12", returned_at: Time.current.utc.iso8601(6) })
    expect(partial).to have_attributes(status: "succeeded", provider: "boh_clover")

    result = Settlements::Calculator.call(event)
    returns = result.items.select { |item| item.dig(:metadata, :adjustment_kind) == "organizer_card_return" }
    expect(returns.sum { |item| item[:amount_cents] }).to eq(700)
    expect(result.attributes).to include(organizer_proceeds_cents: 1000, adjustment_cents: -1000, payable_cents: 0)

    statement = PayoutStatement.call(event: event)
    expect(statement[:totals]).to include(organizer_terminal_cents: 1000, net_proceeds_cents: 0, still_to_come_cents: 0)
    expect(statement[:reconciles]).to be(true)
    summary = EventNightSummary.call(event: event, amounts: true, counts: true)
    expect(summary[:payout]).to include(organizer_terminal_cents: 1000, hafapass_holds_cents: 0)
    expect(summary[:reconciles]).to be(true)
  end

  it "classifies a cash order carrying a terminal payment as cash everywhere, like the calculator" do
    order = create(:order, event: event, source: "box_office", payment_method: "door_cash", subtotal_cents: 1700,
      service_fee_cents: 0, total_cents: 1700)
    create(:order_item, order: order, ticket_type: ticket_type, unit_price_cents: 1700, subtotal_cents: 1700, fee_cents: 0,
      organizer_proceeds_cents: 1700)
    create(:payment, :succeeded, order: order, provider: "boh_clover", amount_cents: 1700, provider_environment: nil)

    expect(PayoutSchedule.for(event).organizer_direct_card_cents).to eq(0)
    expect(PayoutStatement.call(event: event)[:totals]).to include(door_cash_cents: 1700, organizer_terminal_cents: 0)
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

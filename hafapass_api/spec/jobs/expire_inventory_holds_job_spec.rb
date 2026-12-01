require "rails_helper"

RSpec.describe ExpireInventoryHoldsJob do
  it "releases every due order idempotently" do
    order = create(:order, :pending, expires_at: 1.minute.ago)
    item = create(:order_item, order: order)
    hold = create(:inventory_hold, order: order, order_item: item, expires_at: 1.minute.ago)

    expect do
      described_class.perform_now(Time.current)
    end.to change { order.reload.status }.from("pending").to("expired")
      .and change { hold.reload.status }.from("active").to("expired")

    expect do
      described_class.perform_now(Time.current)
    end.not_to change { [order.reload.status, hold.reload.status] }
  end

  describe "with a slow payment provider" do
    let(:event) { create(:event, :published, starts_at: 5.days.from_now) }
    let(:ticket_type) { create(:ticket_type, event: event, price_cents: 2500, quantity_available: 10) }

    before do
      SiteSetting.instance.update!(payment_mode: "test")
      allow(StripeService).to receive_messages(payment_enabled?: true, card_only_intent?: true)
      allow(StripeService).to receive(:create_payment_intent) do
        OpenStruct.new(id: "pi_slow_#{SecureRandom.hex(4)}", client_secret: "secret")
      end
      allow(StripeService).to receive(:cancel_payment_intent).and_return(OpenStruct.new(status: "canceled"))
      # Every status check hangs past the (shortened) provider timeout.
      allow(StripeService).to receive(:retrieve_payment_intent) { sleep 2 }
      stub_const("Commerce::OrderLifecycle::PROVIDER_CHECK_TIMEOUT", 0.2.seconds)
      allow(Rails.logger).to receive(:warn).and_call_original
    end

    def lapsed_order(index)
      order = Commerce::OrderCreator.call(event: event, line_items: [{ ticket_type_id: ticket_type.id, quantity: 2 }],
        buyer_email: "slow-#{index}@example.com", buyer_name: "Slow Buyer").order
      order.update_columns(expires_at: 1.minute.ago)
      order.inventory_holds.update_all(expires_at: 1.minute.ago)
      order
    end

    it "times out each status check, stops at the run budget and leaves the rest for the next run" do
      orders = 3.times.map { |index| lapsed_order(index) }

      # One at a time, so the second order starts after the budget is spent.
      described_class.perform_now(Time.current, budget: 0.3.seconds, concurrency: 1)

      expect(orders.first.reload).to be_expired
      expect(orders.last.reload).to be_pending
      expect(Rails.logger).to have_received(:warn).with(a_string_including('"event":"order_expiry_payment_check_failed"')).at_least(:once)
      expect(Rails.logger).to have_received(:warn).with(a_string_including('"event":"order_expiry_budget_exhausted"'))
      # A deferred order's lapsed holds no longer reserve inventory.
      expect(ticket_type.reload.available_quantity).to eq(10)

      described_class.perform_now(Time.current)
      expect(orders.map { |order| order.reload.status }).to all(eq("expired"))
      expect(StripeService).to have_received(:cancel_payment_intent).exactly(3).times
    end
  end

  describe "a batch of lapsed paid orders" do
    let(:event) { create(:event, :published, starts_at: 5.days.from_now) }
    let(:ticket_type) { create(:ticket_type, event: event, price_cents: 2500, quantity_available: 10) }
    let(:calls) { Hash.new(0) }
    let(:peak) { Hash.new(0) }
    let(:in_flight) { Hash.new(0) }
    let(:lock) { Mutex.new }
    let(:statuses) { {} }
    let(:cancelled_ids) { [] }

    before do
      SiteSetting.instance.update!(payment_mode: "test")
      allow(StripeService).to receive_messages(payment_enabled?: true, card_only_intent?: true)
      allow(StripeService).to receive(:create_payment_intent) do |order, **|
        OpenStruct.new(id: "pi_batch_#{order.id}", client_secret: "secret")
      end
      allow(EmailService).to receive(:send_order_confirmation_async)
    end

    def lapsed_order(index, quantity: 1)
      order = Commerce::OrderCreator.call(event: event, line_items: [{ ticket_type_id: ticket_type.id, quantity: quantity }],
        buyer_email: "batch-#{index}@example.com", buyer_name: "Batch Buyer").order
      order.update_columns(expires_at: 1.minute.ago)
      order.inventory_holds.update_all(expires_at: 1.minute.ago)
      order
    end

    # Waits (bounded) until `expected` provider calls of this kind are in
    # flight together, recording the peak. Serial calls never reach it.
    def provider_call(kind, expected)
      lock.synchronize do
        calls[kind] += 1
        in_flight[kind] += 1
        peak[kind] = [peak[kind], in_flight[kind]].max
      end
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2
      sleep 0.01 until lock.synchronize { peak[kind] >= expected } || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      yield
    ensure
      lock.synchronize { in_flight[kind] -= 1 }
    end

    def stub_provider(expected)
      allow(StripeService).to receive(:retrieve_payment_intent) do |payment|
        provider_call(:retrieve, expected) do
          status = statuses.fetch(payment.provider_payment_id, "requires_payment_method")
          OpenStruct.new(id: payment.provider_payment_id, status: status, livemode: false,
            amount_received: status == "succeeded" ? payment.amount_cents : 0, currency: payment.currency)
        end
      end
      allow(StripeService).to receive(:cancel_payment_intent) do |intent_id, **|
        lock.synchronize { cancelled_ids << intent_id }
        provider_call(:cancel, expected) { OpenStruct.new(status: "canceled") }
      end
    end

    it "checks and cancels the batch's payments in parallel and expires each order once" do
      orders = 4.times.map { |index| lapsed_order(index) }
      stub_provider(4)

      described_class.perform_now(Time.current, concurrency: 4)

      expect(peak).to eq(retrieve: 4, cancel: 4)
      expect(cancelled_ids).to match_array(orders.map { |order| "pi_batch_#{order.id}" })
      expect(orders.map { |order| order.reload.status }).to all(eq("expired"))
      expect(Payment.where(order: orders).pluck(:status).uniq).to eq(["cancelled"])
      expect(InventoryHold.where(order: orders).pluck(:status).uniq).to eq(["expired"])
      expect(ticket_type.reload.available_quantity).to eq(10)
      expect(ReconciliationException.where(order: orders)).not_to exist

      described_class.perform_now(Time.current, concurrency: 4)
      expect(calls).to eq(retrieve: 4, cancel: 4)
    end

    it "fulfils a payment that already succeeded and never cancels it, while expiring the rest of the batch" do
      paid, *unpaid = 3.times.map { |index| lapsed_order(index, quantity: 2) }
      statuses[paid.payments.last.provider_payment_id] = "succeeded"
      stub_provider(3)

      described_class.perform_now(Time.current, concurrency: 3)

      expect(paid.reload).to be_completed
      expect(paid.tickets.count).to eq(2)
      expect(paid.payments.last).to be_succeeded
      expect(unpaid.map { |order| order.reload.status }).to all(eq("expired"))
      expect(cancelled_ids).to match_array(unpaid.map { |order| order.payments.last.provider_payment_id })
      expect(ticket_type.reload.quantity_sold).to eq(2)
    end

    it "leaves an order pending when its provider check fails unexpectedly and still expires the others" do
      broken, *others = 3.times.map { |index| lapsed_order(index) }
      stub_provider(1)
      allow(StripeService).to receive(:retrieve_payment_intent).and_wrap_original do |original, payment|
        raise ArgumentError, "unexpected provider response" if payment.order_id == broken.id

        original.call(payment)
      end
      allow(Sentry).to receive(:capture_exception)
      allow(Rails.logger).to receive(:error).and_call_original

      described_class.perform_now(Time.current, concurrency: 3)

      expect(broken.reload).to be_pending
      expect(broken.payments.last).to be_pending
      expect(others.map { |order| order.reload.status }).to all(eq("expired"))
      expect(Rails.logger).to have_received(:error)
        .with({ event: "order_expiry_failed", order_id: broken.id, error_class: "ArgumentError" }.to_json)
    end
  end

  describe ".provider_concurrency" do
    it "defaults to four and caps a configured value" do
      allow(ENV).to receive(:fetch).and_call_original
      allow(ENV).to receive(:fetch).with("EXPIRY_PROVIDER_CONCURRENCY", "4").and_return("4", "64", "0", "lots")

      expect(4.times.map { described_class.provider_concurrency }).to eq([4, 16, 4, 4])
    end
  end

  it "reports one failed transfer expiry and still expires later invitations exactly once" do
    event = create(:event, :published)
    ticket = create(:ticket, event: event, order: create(:order, event: event),
      ticket_type: create(:ticket_type, event: event))
    failed = create(:ticket_transfer, ticket: ticket, expires_at: 1.minute.ago)
    later_ticket = create(:ticket, event: event, order: create(:order, event: event), ticket_type: ticket.ticket_type)
    later = create(:ticket_transfer, ticket: later_ticket, expires_at: 1.minute.ago)
    failed_version, later_version = failed.token_version, later.token_version
    failure = ActiveRecord::LockWaitTimeout.new("synthetic held parent")
    allow(Sentry).to receive(:capture_exception)
    allow(Rails.logger).to receive(:error)
    allow(TicketTransfers::Manager).to receive(:expire!).and_wrap_original do |original, transfer, **options|
      raise failure if transfer.id == failed.id

      original.call(transfer, **options)
    end

    described_class.perform_now(Time.current)

    expect(failed.reload).to be_pending
    expect(failed).not_to be_active
    expect(failed.token_version).to eq(failed_version)
    expect(later.reload).to be_expired
    expect(later.token_version).to eq(later_version + 1)
    expect(AuditLog.where(action: "ticket_transfer.expired", auditable: later).count).to eq(1)
    expect(AuditLog.where(action: "ticket_transfer.expired", auditable: failed)).not_to exist
    expect(Sentry).to have_received(:capture_exception).with(failure)
    expect(Rails.logger).to have_received(:error).with({ event: "ticket_transfer_expiry_failed",
      ticket_transfer_id: failed.id, error_class: failure.class.name }.to_json)

    described_class.perform_now(Time.current)
    expect(later.reload.token_version).to eq(later_version + 1)
    expect(AuditLog.where(action: "ticket_transfer.expired", auditable: later).count).to eq(1)
  end

  it "requeues expired waitlist offers and closes stale transfer invitations" do
    event = create(:event, :published)
    type = create(:ticket_type, event: event)
    entry = create(:waitlist_entry, event: event, ticket_type: type, status: :offered)
    offer = create(:waitlist_offer, waitlist_entry: entry, event: event, ticket_type: type,
      expires_at: 1.minute.ago)
    order = create(:order, event: event)
    item = create(:order_item, order: order, ticket_type: type)
    ticket = create(:ticket, order: order, event: event, ticket_type: type, order_item: item)
    transfer = create(:ticket_transfer, ticket: ticket, expires_at: 1.minute.ago)

    described_class.perform_now(Time.current)

    expect(offer.reload).to be_expired
    expect(entry.reload).to be_waiting
    expect(transfer.reload).to be_expired
  end
end

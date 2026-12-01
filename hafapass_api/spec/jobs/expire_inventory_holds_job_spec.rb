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

    it "defers orders whose status check times out, stops at the run budget on the parallel path, and expires them once Stripe answers" do
      orders = 5.times.map { |index| lapsed_order(index) }
      allow(Rails.logger).to receive(:warn).and_call_original

      # Two checks at a time: the first batch spends the budget, so the
      # second batch never starts.
      described_class.perform_now(Time.current, budget: 0.1.seconds, concurrency: 2)

      expect(StripeService).to have_received(:retrieve_payment_intent).twice
      # An unknown status is never treated as unpaid: nothing is released or cancelled.
      expect(orders.map { |order| order.reload.status }).to all(eq("pending"))
      expect(StripeService).not_to have_received(:cancel_payment_intent)
      expect(Rails.logger).to have_received(:warn)
        .with(a_string_including('"event":"order_expiry_payment_check_failed"', '"outcome":"deferred"')).twice
      expect(Rails.logger).to have_received(:warn)
        .with({ event: "order_expiry_lookups_deferred", deferred_orders: 2 }.to_json)
      expect(Rails.logger).to have_received(:warn)
        .with({ event: "order_expiry_budget_exhausted", deferred_orders: 3, budget_seconds: 0.1 }.to_json)
      # A deferred order's lapsed holds no longer reserve inventory.
      expect(ticket_type.reload.available_quantity).to eq(10)

      allow(StripeService).to receive(:retrieve_payment_intent) do |payment|
        OpenStruct.new(id: payment.provider_payment_id, status: "requires_payment_method", livemode: false)
      end
      described_class.perform_now(Time.current, concurrency: 2)
      expect(orders.map { |order| order.reload.status }).to all(eq("expired"))
      expect(StripeService).to have_received(:cancel_payment_intent).exactly(5).times
      expect(Payment.where(order: orders).where.not(provider_cancel_due_at: nil)).not_to exist
    end
  end

  describe "lookups that keep timing out" do
    let(:event) { create(:event, :published, starts_at: 5.days.from_now) }
    let(:ticket_type) { create(:ticket_type, event: event, price_cents: 2500, quantity_available: 10) }

    before do
      SiteSetting.instance.update!(payment_mode: "test")
      allow(StripeService).to receive_messages(payment_enabled?: true, card_only_intent?: true)
      allow(StripeService).to receive(:create_payment_intent) do
        OpenStruct.new(id: "pi_rotate_#{SecureRandom.hex(4)}", client_secret: "secret")
      end
      allow(StripeService).to receive(:cancel_payment_intent).and_return(OpenStruct.new(status: "canceled"))
      stub_const("Commerce::OrderLifecycle::PROVIDER_CHECK_TIMEOUT", 0.2.seconds)
    end

    def lapsed_order(index)
      order = Commerce::OrderCreator.call(event: event, line_items: [{ ticket_type_id: ticket_type.id, quantity: 1 }],
        buyer_email: "rotate-#{index}@example.com", buyer_name: "Rotate Buyer").order
      order.update_columns(expires_at: 1.minute.ago)
      order.inventory_holds.update_all(expires_at: 1.minute.ago)
      order
    end

    it "starts each run at a rotating point so timed-out orders can't hold back a responsive one" do
      stuck = 2.times.map { |index| lapsed_order(index) }
      responsive = lapsed_order(2)
      stuck_intents = stuck.map { |order| order.payments.last.provider_payment_id }
      allow(StripeService).to receive(:retrieve_payment_intent) do |payment|
        sleep 1 if stuck_intents.include?(payment.provider_payment_id)
        OpenStruct.new(id: payment.provider_payment_id, status: "requires_payment_method", livemode: false)
      end

      # Scanning from the lowest id, one batch per run would only ever reach
      # the stuck orders. A run that starts after them reaches the responsive one.
      allow(Random).to receive(:rand).and_return(2)
      described_class.perform_now(Time.current, budget: 0, concurrency: 1)

      expect(responsive.reload).to be_expired
      expect(stuck.map { |order| order.reload.status }).to all(eq("pending"))
    end

    it "releases a lapsed seat order whose lookup times out instead of keeping the seat reserved" do
      order = lapsed_order(3)
      event.update!(venue: create(:venue))
      configuration = create(:event_seating_configuration, event: event)
      session = configuration.seat_hold_sessions.create!(token_digest: Digest::SHA256.hexdigest("seat-#{order.id}"),
        status: :claimed, order: order, expires_at: 1.minute.ago)
      seat = create(:event_seat, event_seating_configuration: configuration)
      session.seat_holds.create!(event_seat: seat, status: :claimed, unit_price_cents: 2500)
      allow(StripeService).to receive(:retrieve_payment_intent) { sleep 1 }
      # The release's own cancel fails too, so the payment stays unresolved.
      allow(StripeService).to receive(:cancel_payment_intent).and_raise(Stripe::RateLimitError.new("slow"))
      allow(Rails.logger).to receive(:warn).and_call_original

      described_class.perform_now(Time.current, concurrency: 1)

      expect(Rails.logger).to have_received(:warn)
        .with(a_string_including('"event":"order_expiry_payment_check_failed"', '"outcome":"released_with_follow_up"'))
      expect(order.reload).to be_expired
      expect(session.reload).to be_status_expired
      expect(session.seat_holds.pluck(:status)).to all(eq("expired"))
      # The seat can be held again right away.
      fresh = configuration.seat_hold_sessions.create!(token_digest: Digest::SHA256.hexdigest("fresh-#{order.id}"),
        expires_at: 5.minutes.from_now)
      expect { fresh.seat_holds.create!(event_seat: seat, status: :active, unit_price_cents: 2500) }.not_to raise_error
      # The unresolved intent is due for the cancel follow-up.
      payment = order.payments.order(:id).last
      expect(payment.provider_cancel_due_at).to be_present
      expect(Commerce::ProviderCancelFollowUp.due(at: payment.provider_cancel_due_at)).to include(payment)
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
      allow(StripeService).to receive(:retrieve_payment_intent) do |payment|
        raise ArgumentError, "unexpected provider response" if payment.order_id == broken.id

        OpenStruct.new(id: payment.provider_payment_id, status: "requires_payment_method", livemode: false)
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

  describe "when Stripe fails" do
    let(:event) { create(:event, :published, starts_at: 5.days.from_now) }
    let(:ticket_type) { create(:ticket_type, event: event, price_cents: 2500, quantity_available: 10) }
    let(:statuses) { {} }
    let(:lookup_errors) { {} }
    let(:cancel_errors) { {} }
    let(:cancel_calls) { [] }
    let(:succeeds_before_cancel) { [] }
    let(:cancel_hooks) { [] }
    let(:rate_limited) { Stripe::RateLimitError.new("Too many requests", http_status: 429) }

    before do
      SiteSetting.instance.update!(payment_mode: "test")
      allow(StripeService).to receive_messages(payment_enabled?: true, card_only_intent?: true)
      allow(StripeService).to receive(:create_payment_intent) do |order, **|
        OpenStruct.new(id: "pi_fail_#{order.id}", client_secret: "secret")
      end
      allow(StripeService).to receive(:retrieve_payment_intent) do |payment|
        id = payment.provider_payment_id
        raise lookup_errors[id] if lookup_errors[id]

        status = statuses.fetch(id, "requires_payment_method")
        OpenStruct.new(id: id, status: status, livemode: false, currency: payment.currency,
          amount_received: status == "succeeded" ? payment.amount_cents : 0)
      end
      allow(StripeService).to receive(:cancel_payment_intent) do |id, idempotency_key:, **|
        cancel_calls << [id, idempotency_key]
        cancel_hooks.shift&.call
        statuses[id] = "succeeded" if succeeds_before_cancel.include?(id)
        raise cancel_errors[id] if cancel_errors[id]
        # Stripe refuses to cancel a succeeded intent.
        raise Stripe::InvalidRequestError.new("This PaymentIntent's status is succeeded", nil) if statuses[id] == "succeeded"

        statuses[id] = "canceled"
        OpenStruct.new(id: id, status: "canceled")
      end
      allow(EmailService).to receive(:send_order_confirmation_async)
      allow(LateCaptureRefundJob).to receive(:perform_later)
      allow(Sentry).to receive(:capture_exception)
    end

    def lapsed_order(index, lapsed: 1.minute)
      order = Commerce::OrderCreator.call(event: event, line_items: [{ ticket_type_id: ticket_type.id, quantity: 1 }],
        buyer_email: "fail-#{index}@example.com", buyer_name: "Failing Buyer").order
      order.update_columns(expires_at: lapsed.ago)
      order.inventory_holds.update_all(expires_at: lapsed.ago)
      order
    end

    def intent_id(order) = order.payments.last.provider_payment_id

    it "leaves an order pending when the status lookup is rate limited and expires it on the next run" do
      limited, other = 2.times.map { |index| lapsed_order(index) }
      lookup_errors[intent_id(limited)] = rate_limited

      described_class.perform_now(Time.current, concurrency: 2)

      expect(limited.reload).to be_pending
      expect(limited.payments.last).to be_pending
      expect(other.reload).to be_expired
      expect(cancel_calls.map(&:first)).to eq([intent_id(other)])
      expect(Sentry).not_to have_received(:capture_exception)

      lookup_errors.clear
      described_class.perform_now(Time.current, concurrency: 2)

      expect(limited.reload).to be_expired
      expect(cancel_calls.map(&:first)).to eq([intent_id(other), intent_id(limited)])
    end

    it "fulfils an order whose payment succeeded while its lookup was rate limited" do
      order = lapsed_order(0)
      lookup_errors[intent_id(order)] = rate_limited
      described_class.perform_now(Time.current)
      statuses[intent_id(order)] = "succeeded"
      lookup_errors.clear

      described_class.perform_now(Time.current)

      expect(order.reload).to be_completed
      expect(order.tickets.count).to eq(1)
      expect(cancel_calls).to be_empty
    end

    it "releases an order whose lookup keeps failing past the defer limit, and the follow-up rechecks before cancelling" do
      order = lapsed_order(0, lapsed: Commerce::OrderLifecycle::PROVIDER_CHECK_DEFER_LIMIT + 1.minute)
      lookup_errors[intent_id(order)] = rate_limited
      cancel_errors[intent_id(order)] = rate_limited

      described_class.perform_now(Time.current)

      expect(order.reload).to be_expired
      payment = order.payments.last
      expect(payment).to be_cancelled
      expect(payment.provider_cancel_due_at).to be > Time.current

      lookup_errors.clear
      cancel_errors.clear
      statuses[intent_id(order)] = "succeeded"
      ProviderCancelFollowUpJob.perform_now(3.hours.from_now)

      expect(payment.reload).to be_succeeded
      expect(payment.provider_cancel_due_at).to be_nil
      expect(order.reconciliation_exceptions.pluck(:code)).to include("late_payment_success_after_inventory_release")
      expect(LateCaptureRefundJob).to have_received(:perform_later).with(payment.id)
      expect(cancel_calls.map(&:first)).to eq([intent_id(order)]) # the refused first attempt only
    end

    it "retries a rate-limited cancel with backoff until Stripe confirms it" do
      order = lapsed_order(0)
      cancel_errors[intent_id(order)] = rate_limited

      described_class.perform_now(Time.current)

      payment = order.payments.last
      expect(order.reload).to be_expired
      expect(payment.reload).to be_cancelled
      first_due = payment.provider_cancel_due_at
      expect(first_due).to be_within(5.seconds).of(Time.current + Commerce::ProviderCancelFollowUp.backoff(0))
      issue = order.reconciliation_exceptions.sole
      expect(issue).to have_attributes(code: "provider_payment_cancel_failed", status: "open")
      expect(Sentry).to have_received(:capture_exception).with(rate_limited).once

      # Not due yet: nothing is sent.
      ProviderCancelFollowUpJob.perform_now(Time.current)
      expect(cancel_calls.size).to eq(1)

      # Due and still limited: one more attempt, a longer wait, no second exception.
      ProviderCancelFollowUpJob.perform_now(first_due + 1.second)
      expect(cancel_calls.size).to eq(2)
      expect(payment.reload.provider_cancel_attempts).to eq(1)
      expect(payment.provider_cancel_due_at).to be > first_due
      expect(order.reconciliation_exceptions.count).to eq(1)
      expect(Sentry).to have_received(:capture_exception).once

      cancel_errors.clear
      ProviderCancelFollowUpJob.perform_now(payment.provider_cancel_due_at + 1.second)

      expect(cancel_calls.map(&:last)).to eq(["cancel:payment:#{payment.id}", "cancel:payment:#{payment.id}:retry:1",
        "cancel:payment:#{payment.id}:retry:2"])
      expect(statuses[intent_id(order)]).to eq("canceled")
      expect(payment.reload.provider_cancel_due_at).to be_nil
      expect(issue.reload).to be_resolved
      expect(AuditLog.where(action: "reconciliation_exception.resolved", auditable: issue).count).to eq(1)

      ProviderCancelFollowUpJob.perform_now(1.day.from_now)
      expect(cancel_calls.size).to eq(3)
    end

    it "never cancels a payment found succeeded on recheck: it records the late capture and queues the refund" do
      order = lapsed_order(0)
      # The buyer's payment succeeds after the lookup, so Stripe refuses the cancel.
      succeeds_before_cancel << intent_id(order)

      described_class.perform_now(Time.current)

      payment = order.payments.last
      expect(order.reload).to be_expired
      expect(payment.reload.provider_cancel_due_at).to be_present

      ProviderCancelFollowUpJob.perform_now(payment.provider_cancel_due_at + 1.second)

      expect(payment.reload).to be_succeeded
      expect(payment.provider_cancel_due_at).to be_nil
      expect(statuses[intent_id(order)]).to eq("succeeded")
      expect(cancel_calls.size).to eq(1)
      expect(order.reconciliation_exceptions.pluck(:code))
        .to contain_exactly("provider_payment_cancel_failed", "late_payment_success_after_inventory_release")
      expect(LateCaptureRefundJob).to have_received(:perform_later).with(payment.id).once
      expect(order.tickets).to be_empty
    end

    it "cancels a payment whose release committed but whose cancel never ran" do
      order = lapsed_order(0)
      # The process stops after the release commits, before the cancel.
      Commerce::OrderLifecycle.expire_after_provider_check!(order, nil, at: Time.current)

      payment = order.payments.last
      expect(order.reload).to be_expired
      expect(payment.reload).to be_cancelled
      expect(payment.provider_cancel_due_at)
        .to be_within(5.seconds).of(Time.current + Commerce::ProviderCancelFollowUp::FIRST_RETRY_AFTER)

      # Within the grace period the release's own cancel still owns it.
      ProviderCancelFollowUpJob.perform_now(Time.current)
      expect(cancel_calls).to be_empty

      ProviderCancelFollowUpJob.perform_now(payment.provider_cancel_due_at + 1.second)

      expect(cancel_calls).to eq([[intent_id(order), "cancel:payment:#{payment.id}:retry:1"]])
      expect(payment.reload.provider_cancel_due_at).to be_nil
      expect(order.reconciliation_exceptions).not_to exist
    end

    it "clears the follow-up without cancelling when Stripe already reports the intent cancelled" do
      order = lapsed_order(0)
      Commerce::OrderLifecycle.expire_after_provider_check!(order, nil, at: Time.current)
      statuses[intent_id(order)] = "canceled"
      payment = order.payments.last.reload

      ProviderCancelFollowUpJob.perform_now(payment.provider_cancel_due_at + 1.second)

      expect(cancel_calls).to be_empty
      expect(payment.reload.provider_cancel_due_at).to be_nil
    end

    it "retries a due cancel even when the expiry backlog uses the whole expiry budget" do
      released = lapsed_order(0)
      cancel_errors[intent_id(released)] = rate_limited
      described_class.perform_now(Time.current)
      payment = released.payments.last.reload
      due_at = payment.provider_cancel_due_at
      cancel_errors.clear
      backlog = 3.times.map { |index| lapsed_order(index + 1) }
      run_at = due_at + 1.second

      # No expiry budget: the follow-up still runs, and runs before expiry.
      described_class.perform_now(run_at, budget: 0, concurrency: 1)

      expect(cancel_calls.map(&:first).first(2)).to eq([intent_id(released), intent_id(released)])
      expect(payment.reload.provider_cancel_due_at).to be_nil
      expect(released.reconciliation_exceptions.sole).to be_resolved
      # Expiry then starts only its one guaranteed batch.
      expect(backlog.count { |order| order.reload.expired? }).to eq(1)
    end

    it "ignores a stale run's failure after another run took over its lease and Stripe confirmed the cancel" do
      order = lapsed_order(0)
      cancel_errors[intent_id(order)] = rate_limited
      described_class.perform_now(Time.current)
      payment = order.payments.last.reload
      issue = order.reconciliation_exceptions.sole
      follow_up = Commerce::ProviderCancelFollowUp

      # Run A claims the payment and sends its cancel.
      stale = follow_up.check(payment, at: payment.provider_cancel_due_at + 1.second)
      expect(follow_up.settle!(stale)).to be(true)
      cancel_errors.clear
      cancel_hooks << lambda do
        # A's request outlives its lease. Run B takes the payment over and
        # Stripe confirms B's cancel.
        current = follow_up.check(Payment.find(payment.id), at: stale.lease.due_at + 1.second)
        expect(current.attempt).to eq(2)
        expect(follow_up.settle!(current)).to be(true)
        follow_up.cancel!(current)
        expect(payment.reload).to have_attributes(provider_cancel_due_at: nil, provider_cancel_attempts: 2)
        expect(issue.reload).to be_resolved
        # Then A's own request fails.
        cancel_errors[intent_id(order)] = rate_limited
      end

      follow_up.cancel!(stale)

      expect(cancel_calls.size).to eq(3)
      expect(payment.reload).to have_attributes(provider_cancel_due_at: nil, provider_cancel_attempts: 2)
      expect(issue.reload).to be_resolved
      expect(order.reconciliation_exceptions.open).not_to exist
      expect(Sentry).to have_received(:capture_exception).once # the release's own failed cancel
      # Every later step of the stale run is a no-op too.
      expect(follow_up.settle!(stale)).to be(false)
      follow_up.cancel!(stale)
      expect(follow_up.settled!(payment, resolve: true, lease: stale.lease)).to be(false)
      expect(cancel_calls.size).to eq(3)
    end

    it "keeps the new owner's retry when a stale run later sees the intent cancelled" do
      order = lapsed_order(0)
      cancel_errors[intent_id(order)] = rate_limited
      described_class.perform_now(Time.current)
      payment = order.payments.last.reload
      follow_up = Commerce::ProviderCancelFollowUp

      stale = follow_up.check(payment, at: payment.provider_cancel_due_at + 1.second)
      current = follow_up.check(payment.reload, at: stale.lease.due_at + 1.second)
      expect(follow_up.settle!(current)).to be(true)
      follow_up.cancel!(current) # still rate limited: B schedules its next attempt
      rescheduled = payment.reload.provider_cancel_due_at
      expect(rescheduled).to be > stale.lease.due_at

      seen_cancelled = stale.with(intent: OpenStruct.new(id: intent_id(order), status: "canceled", livemode: false))
      expect(follow_up.settle!(seen_cancelled)).to be(false)
      follow_up.failed!(payment, rate_limited, attempt: stale.attempt, lease: stale.lease)

      expect(payment.reload).to have_attributes(provider_cancel_due_at: rescheduled, provider_cancel_attempts: 2)
      expect(order.reconciliation_exceptions.sole).to have_attributes(status: "open")
    end
  end

  describe "the public cache grace" do
    let(:event) { create(:event, :published, starts_at: 5.days.from_now) }
    let(:ticket_type) { create(:ticket_type, event: event, price_cents: 2500, quantity_available: 10) }

    def order_lapsed(seconds_ago)
      order = Commerce::OrderCreator.call(event: event, line_items: [{ ticket_type_id: ticket_type.id, quantity: 1 }],
        buyer_email: "grace-#{seconds_ago}@example.com", buyer_name: "Grace Buyer", payment_required: true).order
      order.update_columns(expires_at: seconds_ago.seconds.ago)
      order.inventory_holds.update_all(expires_at: seconds_ago.seconds.ago)
      order
    end

    it "clears an order only once no cached public page can count its holds, without invalidating the cache" do
      allow(StripeService).to receive_messages(payment_enabled?: true, card_only_intent?: true)
      allow(StripeService).to receive(:create_payment_intent) { OpenStruct.new(id: "pi_grace_#{SecureRandom.hex(4)}", client_secret: "s") }
      allow(StripeService).to receive(:retrieve_payment_intent) do |payment|
        OpenStruct.new(id: payment.provider_payment_id, status: "requires_payment_method", livemode: false)
      end
      allow(StripeService).to receive(:cancel_payment_intent).and_return(OpenStruct.new(status: "canceled"))
      SiteSetting.instance.update!(payment_mode: "test")
      recent = order_lapsed(5)
      settled = order_lapsed(InventoryHold::PUBLIC_RELEASE_LOOKBACK.to_i + 5)

      expect { described_class.perform_now(Time.current) }.not_to(change { PublicEventCache.generation })

      expect(recent.reload).to be_pending
      expect(settled.reload).to be_expired
      # The recent order's lapsed hold already stopped counting.
      expect(ticket_type.reload.available_quantity).to eq(10)
    end

    it "clears orders holding a seat, a promo use or a waitlist offer as soon as they lapse" do
      allow(StripeService).to receive_messages(payment_enabled?: true, card_only_intent?: true)
      allow(StripeService).to receive(:create_payment_intent) { OpenStruct.new(id: "pi_grace_#{SecureRandom.hex(4)}", client_secret: "s") }
      allow(StripeService).to receive(:retrieve_payment_intent) do |payment|
        OpenStruct.new(id: payment.provider_payment_id, status: "requires_payment_method", livemode: false)
      end
      allow(StripeService).to receive(:cancel_payment_intent).and_return(OpenStruct.new(status: "canceled"))
      SiteSetting.instance.update!(payment_mode: "test")
      event.update!(venue: create(:venue))
      configuration = create(:event_seating_configuration, event: event)

      seated = order_lapsed(3)
      session = configuration.seat_hold_sessions.create!(token_digest: Digest::SHA256.hexdigest("grace-seat"),
        status: :claimed, order: seated, expires_at: 3.seconds.ago)
      seat = create(:event_seat, event_seating_configuration: configuration)
      session.seat_holds.create!(event_seat: seat, status: :claimed, unit_price_cents: 2500)
      promoted = order_lapsed(4)
      PromoRedemption.create!(promo_code: create(:promo_code, event: event), order: promoted, discount_cents: 0)
      plain = order_lapsed(5)

      described_class.perform_now(Time.current)

      expect(seated.reload).to be_expired
      expect(session.reload).to be_status_expired
      expect(promoted.reload).to be_expired
      expect(plain.reload).to be_pending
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

require "rails_helper"

RSpec.describe "Commerce order lifecycle" do
  let(:organizer_profile) { create(:organizer_profile) }
  let(:event) do
    create(:event, :published, organizer_profile: organizer_profile, starts_at: 5.days.from_now, max_capacity: 10)
  end
  let(:ticket_type) do
    create(:ticket_type, event: event, name: "Launch GA", price_cents: 2500, quantity_available: 10, max_per_order: 10)
  end

  before do
    allow(EmailService).to receive(:send_order_confirmation_async)
    allow(EmailService).to receive(:send_ticket_email_async)
  end

  def create_pending_order(quantity: 1, promo_code: nil, intent_id: "pi_#{SecureRandom.hex(4)}")
    allow(StripeService).to receive(:payment_enabled?).and_return(true)
    allow(StripeService).to receive(:create_payment_intent).and_return(
      OpenStruct.new(id: intent_id, client_secret: "#{intent_id}_secret")
    )

    Commerce::OrderCreator.call(
      event: event,
      line_items: [{ ticket_type_id: ticket_type.id, quantity: quantity }],
      buyer_email: "buyer@example.com",
      buyer_name: "Buyer",
      promo_code: promo_code
    )
  end

  it "creates immutable item snapshots and expiring holds without claiming sold inventory" do
    result = create_pending_order(quantity: 2)
    item = result.order.order_items.first

    expect(result.order).to be_pending
    expect(item).to have_attributes(name: "Launch GA", unit_price_cents: 2500, quantity: 2, subtotal_cents: 5000)
    expect(result.order.inventory_holds.first).to be_active
    expect(ticket_type.reload.quantity_sold).to eq(0)
    expect(ticket_type.available_quantity).to eq(8)
    expect(result.order.tickets).to be_empty

    ticket_type.update!(name: "Renamed", price_cents: 9000)
    expect(item.reload).to have_attributes(name: "Launch GA", unit_price_cents: 2500)
    expect(item.update(name: "Tampered")).to be(false)
  end

  it "uses the durable local payment idempotency key for the provider call" do
    create_pending_order(intent_id: "pi_idempotent")

    expect(StripeService).to have_received(:create_payment_intent).with(
      an_instance_of(Order),
      idempotency_key: match(/payment:order:/), payment: an_instance_of(Payment)
    )
  end

  it "completes a paid order and reports a minimal gap when audit SQL fails" do
    result = create_pending_order(quantity: 2)
    allow(Sentry).to receive(:capture_exception)
    # A real failing SQL statement aborts its transaction on PostgreSQL. The
    # audit savepoint must recover before ticket/order writes can continue.
    allow(AuditLog).to receive(:create_or_find_by!) do
      AuditLog.connection.execute("SELECT * FROM missing_audit_storage")
    end

    expect(Commerce::OrderLifecycle.complete!(result.order, payment: result.payment)).to eq(:completed)
    expect(result.order.reload).to be_completed
    expect(result.payment.reload).to be_succeeded
    expect(result.order.tickets.count).to eq(2)
    expect(result.order.tickets.pluck(:qr_code)).to all(be_present)
    marker = AuditWriteFailure.find_by!(action: "order.completed", auditable_id: result.order.id)
    expect(marker).to have_attributes(event_id: event.id, organization_id: event.organization_id)
    expect(Sentry).to have_received(:capture_exception).with(an_instance_of(AuditLogger::WriteError),
      extra: hash_including(action: "order.completed", auditable_id: result.order.id))
    expect(AuditContext.fail_open).to be_nil
  end

  it "still issues tickets if both audit and fallback storage are unavailable" do
    result = create_pending_order
    allow(Sentry).to receive(:capture_exception)
    allow(AuditLog).to receive(:create_or_find_by!).and_raise(ActiveRecord::ConnectionNotEstablished)
    allow(AuditWriteFailure).to receive(:create!).and_raise(ActiveRecord::ConnectionNotEstablished)
    expect(Commerce::OrderLifecycle.complete!(result.order, payment: result.payment)).to eq(:completed)
    expect(result.order.reload).to be_completed
    expect(result.order.tickets.count).to eq(1)
    expect(Sentry).to have_received(:capture_exception).with(an_instance_of(AuditLogger::WriteError),
      extra: hash_including(action: "order.completed", fallback_failed: true))
  end

  it "finalizes inventory and issues each entitlement exactly once" do
    result = create_pending_order(quantity: 2)

    expect do
      Commerce::OrderLifecycle.complete!(
        result.order,
        payment: result.payment,
        provider_amount_cents: result.payment.amount_cents,
        provider_currency: "usd"
      )
    end.to change(Ticket, :count).by(2)

    expect(result.order.reload).to be_completed
    expect(result.payment.reload).to be_succeeded
    expect(result.order.inventory_holds).to all(be_consumed)
    expect(ticket_type.reload.quantity_sold).to eq(2)
    expect(result.order.tickets.pluck(:qr_code)).to all(be_present)
    expect(AuditLog.find_by!(auditable: result.order, action: "order.completed")).to have_attributes(
      organization_id: event.organization_id, event_id: event.id, outcome: "succeeded")
    expect(EmailService).to have_received(:send_order_confirmation_async).with(result.order).once
    expect(EmailService).not_to have_received(:send_ticket_email_async)

    expect do
      Commerce::OrderLifecycle.complete!(
        result.order,
        payment: result.payment,
        provider_amount_cents: result.payment.amount_cents,
        provider_currency: "usd"
      )
    end.not_to change(Ticket, :count)
    expect(AuditLog.where(auditable: result.order, action: "order.completed").count).to eq(1)
  end

  it "quarantines provider amount and currency mismatches without issuing inventory" do
    result = create_pending_order

    expect do
      Commerce::OrderLifecycle.complete!(
        result.order,
        payment: result.payment,
        provider_amount_cents: result.payment.amount_cents + 1,
        provider_currency: "eur"
      )
    end.to change(ReconciliationException, :count).by(1)

    expect(result.order.reload).to be_pending
    expect(result.payment.reload).to be_pending
    expect(result.order.tickets).to be_empty
    expect(ticket_type.reload.quantity_sold).to eq(0)
  end

  [:partial, :full].each do |refund_kind|
    it "preserves a #{refund_kind} refund when delayed capture success and failure arrive" do
      result = create_pending_order
      refund_amount = refund_kind == :full ? result.payment.amount_cents : 1000
      Commerce::OrderLifecycle.complete!(result.order, payment: result.payment)
      allow(StripeService).to receive(:refund_payment).and_return(
        OpenStruct.new(id: "re_late_capture_#{refund_amount}", status: "succeeded", amount: refund_amount, currency: "usd")
      )
      Commerce::RefundCreator.call(order: result.order, amount_cents: refund_amount,
        idempotency_key: "refund-before-late-capture")
      expected_status = refund_amount == result.payment.amount_cents ? "refunded" : "partially_refunded"
      succeeded_at = result.payment.reload.succeeded_at
      tickets = result.order.tickets.pluck(:id, :status)
      quantity_sold = ticket_type.reload.quantity_sold

      expect(Commerce::OrderLifecycle.complete!(result.order, payment: result.payment,
        provider_amount_cents: result.payment.amount_cents, provider_currency: "usd")).to eq(:unchanged)
      Commerce::OrderLifecycle.fail!(result.order, payment: result.payment, failure_code: "delayed_failure")

      expect(result.payment.reload).to have_attributes(status: expected_status, succeeded_at: succeeded_at,
        failed_at: nil, refunded_cents: refund_amount)
      expect(result.order.reload).to have_attributes(status: expected_status, refunded_cents: refund_amount)
      expect(result.order.tickets.pluck(:id, :status)).to eq(tickets)
      expect(ticket_type.reload.quantity_sold).to eq(quantity_sold)
    end
  end

  it "records late payment success after an expired hold instead of overselling" do
    result = create_pending_order
    allow(StripeService).to receive(:cancel_payment_intent).and_return(
      OpenStruct.new(id: result.payment.provider_payment_id, status: "canceled")
    )
    result.order.update_columns(expires_at: 1.minute.ago)
    result.order.inventory_holds.update_all(expires_at: 1.minute.ago)

    ExpireInventoryHoldsJob.perform_now(Time.current)
    expect(result.order.reload).to be_expired
    expect(AuditLog.find_by!(auditable: result.order, action: "order.expired")).to have_attributes(
      organization_id: event.organization_id, event_id: event.id, outcome: "succeeded")
    expect(StripeService).to have_received(:cancel_payment_intent).with(
      result.payment.provider_payment_id,
      idempotency_key: "cancel:payment:#{result.payment.id}", payment: result.payment
    )

    expect do
      Commerce::OrderLifecycle.complete!(
        result.order,
        payment: result.payment,
        provider_amount_cents: result.payment.amount_cents,
        provider_currency: "usd"
      )
    end.to change(ReconciliationException, :count).by(1)

    expect(result.order.reload).to be_expired
    expect(result.payment.reload).to be_succeeded
    expect(ticket_type.reload.quantity_sold).to eq(0)
  end

  describe "expiring a hold whose payment already succeeded" do
    include ActiveJob::TestHelper

    def lapsed_test_mode_order(quantity: 1, promo_code: nil)
      SiteSetting.instance.update!(payment_mode: "test")
      allow(StripeService).to receive(:card_only_intent?).and_return(true)
      result = create_pending_order(quantity: quantity, promo_code: promo_code)
      expect(result.payment.provider_environment).to eq("test")
      result.order.update_columns(expires_at: 1.minute.ago)
      result.order.inventory_holds.update_all(expires_at: 1.minute.ago)
      result
    end

    def stub_intent(result, status:, amount: result.payment.amount_cents)
      allow(StripeService).to receive(:retrieve_payment_intent).with(result.payment).and_return(
        OpenStruct.new(id: result.payment.provider_payment_id, status: status, amount_received: amount,
          currency: "usd", livemode: false))
      allow(StripeService).to receive(:cancel_payment_intent).and_return(OpenStruct.new(status: "canceled"))
    end

    it "fulfils the order normally when its inventory is still free, without cancelling the payment" do
      result = lapsed_test_mode_order(quantity: 2)
      stub_intent(result, status: "succeeded")

      expect(Commerce::OrderLifecycle.expire!(result.order)).to be(false)

      expect(result.order.reload).to be_completed
      expect(result.payment.reload).to be_succeeded
      expect(result.order.tickets.where(status: :issued).count).to eq(2)
      expect(ticket_type.reload.quantity_sold).to eq(2)
      expect(result.order.inventory_holds).to all(be_consumed)
      expect(StripeService).not_to have_received(:cancel_payment_intent)
      expect(ReconciliationException.where(order: result.order)).to be_empty
      expect(AuditLog.find_by!(auditable: result.order, action: "order.completed").metadata).to include("late_completion" => true)
      expect(EmailService).to have_received(:send_order_confirmation_async).with(result.order)
    end

    it "releases the order and queues an automatic refund when the inventory was resold" do
      result = lapsed_test_mode_order(quantity: 2)
      ticket_type.update_columns(quantity_sold: 9)
      stub_intent(result, status: "succeeded")

      expect do
        expect(Commerce::OrderLifecycle.expire!(result.order)).to be(true)
      end.to have_enqueued_job(LateCaptureRefundJob).with(result.payment.id)

      expect(result.order.reload).to be_expired
      expect(result.payment.reload).to be_succeeded
      expect(result.order.tickets).to be_empty
      expect(ticket_type.reload.quantity_sold).to eq(9)
      expect(StripeService).not_to have_received(:cancel_payment_intent)
      expect(ReconciliationException.find_by!(order: result.order).code).to eq("late_payment_success_after_hold_expiry")
    end

    it "does not use the event capacity a later buyer now holds" do
      result = lapsed_test_mode_order(quantity: 2)
      event.update!(max_capacity: 3)
      later = create_pending_order(quantity: 2)
      expect(later.order.inventory_holds.current.sum(:quantity)).to eq(2)
      stub_intent(result, status: "succeeded")

      Commerce::OrderLifecycle.expire!(result.order)

      expect(result.order.reload).to be_expired
      expect(ReconciliationException.find_by!(order: result.order).code).to eq("late_payment_success_after_hold_expiry")
    end

    it "expires and cancels as before when the payment has not succeeded" do
      result = lapsed_test_mode_order
      stub_intent(result, status: "requires_payment_method")
      expect(Commerce::OrderLifecycle.expire!(result.order)).to be(true)
      expect(result.order.reload).to be_expired
      expect(result.payment.reload).to be_cancelled
      expect(result.payment.provider_cancel_due_at).to be_nil
      expect(StripeService).to have_received(:cancel_payment_intent).once
    end

    it "leaves the order pending when the payment cannot be checked, and releases it with a cancel follow-up after the defer limit" do
      result = lapsed_test_mode_order
      stub_intent(result, status: "requires_payment_method")
      allow(StripeService).to receive(:retrieve_payment_intent).with(result.payment).and_raise(Stripe::APIConnectionError, "down")

      expect(Commerce::OrderLifecycle.expire!(result.order)).to be(false)
      expect(result.order.reload).to be_pending
      expect(result.payment.reload).to be_pending
      expect(StripeService).not_to have_received(:cancel_payment_intent)

      later = result.order.expires_at + Commerce::OrderLifecycle::PROVIDER_CHECK_DEFER_LIMIT + 1.minute
      expect(Commerce::OrderLifecycle.expire!(result.order, at: later)).to be(true)
      expect(result.order.reload).to be_expired
      expect(StripeService).to have_received(:cancel_payment_intent).once
      # The cancel succeeded, so nothing is left for the follow-up.
      expect(result.payment.reload.provider_cancel_due_at).to be_nil
    end

    it "never fulfils a mismatched provider amount" do
      result = lapsed_test_mode_order
      stub_intent(result, status: "succeeded", amount: result.payment.amount_cents - 1)

      Commerce::OrderLifecycle.expire!(result.order)

      expect(result.order.reload.tickets).to be_empty
      expect(ReconciliationException.where(order: result.order).pluck(:code)).to include("payment_amount_mismatch")
    end

    it "completes a late payment whose promo code has since run out, with an audit note and no refund" do
      promo = create(:promo_code, event: event, code: "LASTONE", max_uses: 1, discount_type: "fixed", discount_value: 500)
      result = lapsed_test_mode_order(promo_code: "LASTONE")
      other = create(:order, event: event)
      PromoRedemption.create!(promo_code: promo, order: other, discount_cents: 500, status: :finalized, finalized_at: Time.current)
      # Finalizing that earlier use counted it, as production would have.
      promo.update_column(:current_uses, 1)
      stub_intent(result, status: "succeeded")

      expect { Commerce::OrderLifecycle.expire!(result.order) }.not_to have_enqueued_job(LateCaptureRefundJob)

      expect(result.order.reload).to be_completed
      expect(result.order.discount_cents).to eq(500)
      expect(result.order.promo_redemption).to be_finalized
      expect(promo.reload.current_uses).to eq(2)
      audit = AuditLog.find_by!(auditable: promo, action: "promo_code.over_redeemed")
      expect(audit.metadata).to include("order_id" => result.order.id, "max_uses" => 1, "uses_before" => 1)
      expect(result.order.refunds).to be_empty
    end

    it "counts a late capture on an expired order whose code use was released, logging the cap it went over" do
      promo = create(:promo_code, event: event, code: "ONEEACH", max_uses: 5, max_per_buyer: 1, discount_type: "fixed", discount_value: 500)
      result = create_pending_order(promo_code: "ONEEACH")
      redemption = result.order.promo_redemption
      redemption.update!(status: :released, released_at: Time.current)
      earlier = create(:order, event: event, buyer_email: "BUYER@example.com")
      PromoRedemption.create!(promo_code: promo, order: earlier, discount_cents: 500, status: :finalized, finalized_at: Time.current)
      # Finalizing that earlier use counted it, as production would have.
      promo.update_column(:current_uses, 1)

      result.order.with_lock { Commerce::OrderLifecycle.send(:finalize_promo!, result.order, late: true) }

      expect(redemption.reload).to have_attributes(status: "finalized", released_at: nil)
      expect(promo.reload.current_uses).to eq(2)
      audit = AuditLog.find_by!(auditable: promo, action: "promo_code.over_redeemed")
      expect(audit.metadata).to include("order_id" => result.order.id, "cap" => "max_per_buyer", "max_per_buyer" => 1, "uses_before" => 1)
    end

    it "does not count a still-reserved late code use against the buyer's own cap" do
      promo = create(:promo_code, event: event, code: "ONEPER", max_uses: 5, max_per_buyer: 1, discount_type: "fixed", discount_value: 500)
      result = create_pending_order(promo_code: "ONEPER")
      redemption = result.order.promo_redemption
      expect(redemption).to be_reserved

      result.order.with_lock { Commerce::OrderLifecycle.send(:finalize_promo!, result.order, late: true) }

      expect(redemption.reload).to be_finalized
      expect(AuditLog.where(action: "promo_code.over_redeemed")).to be_empty
    end

    it "leaves a released code use alone on an on-time finalize" do
      create(:promo_code, event: event, code: "ONTIME", discount_type: "fixed", discount_value: 500)
      result = create_pending_order(promo_code: "ONTIME")
      result.order.promo_redemption.update!(status: :released, released_at: Time.current)

      Commerce::OrderLifecycle.send(:finalize_promo!, result.order)
      expect(result.order.promo_redemption.reload).to be_released
    end

    it "records no over-redemption when the late payment's promo use is still available" do
      create(:promo_code, event: event, code: "PLENTY", max_uses: 5, discount_type: "fixed", discount_value: 500)
      result = lapsed_test_mode_order(promo_code: "PLENTY")
      stub_intent(result, status: "succeeded")

      Commerce::OrderLifecycle.expire!(result.order)

      expect(result.order.reload).to be_completed
      expect(AuditLog.where(action: "promo_code.over_redeemed")).to be_empty
    end

    it "queues the automatic refund when a webhook reports success after the order was released" do
      result = create_pending_order
      allow(StripeService).to receive(:cancel_payment_intent).and_return(OpenStruct.new(status: "canceled"))
      Commerce::OrderLifecycle.cancel!(result.order)

      expect do
        Commerce::OrderLifecycle.complete!(result.order, payment: result.payment,
          provider_amount_cents: result.payment.amount_cents, provider_currency: "usd")
      end.to have_enqueued_job(LateCaptureRefundJob).with(result.payment.id)
      expect(ReconciliationException.find_by!(order: result.order).code).to eq("late_payment_success_after_inventory_release")
    end
  end

  it "enforces event capacity across ticket types using active holds" do
    event.update!(max_capacity: 1)
    other_type = create(:ticket_type, event: event, quantity_available: 10, max_per_order: 10)
    create_pending_order

    expect do
      Commerce::OrderCreator.call(
        event: event,
        line_items: [{ ticket_type_id: other_type.id, quantity: 1 }],
        buyer_email: "other@example.com",
        buyer_name: "Other"
      )
    end.to raise_error(Commerce::OrderCreator::CheckoutError, /event capacity/)
  end

  it "reserves, releases, and finalizes limited and unlimited promo uses" do
    limited = create(:promo_code, event: event, code: "ONLYONE", max_uses: 1, discount_type: "fixed", discount_value: 500)
    first = create_pending_order(promo_code: limited.code)
    expect(first.order.promo_redemption).to be_reserved

    expect do
      create_pending_order(promo_code: limited.code)
    end.to raise_error(Commerce::OrderCreator::CheckoutError, /no longer available/)

    Commerce::OrderLifecycle.cancel!(first.order)
    expect(first.order.promo_redemption.reload).to be_released
    expect(AuditLog.find_by!(auditable: first.order, action: "order.cancelled")).to have_attributes(
      organization_id: event.organization_id, event_id: event.id, outcome: "succeeded")

    third = create_pending_order(promo_code: limited.code)
    Commerce::OrderLifecycle.complete!(
      third.order,
      payment: third.payment,
      provider_amount_cents: third.payment.amount_cents,
      provider_currency: "usd"
    )
    expect(limited.reload.current_uses).to eq(1)
    expect(third.order.promo_redemption.reload).to be_finalized

    unlimited = create(:promo_code, event: event, code: "OPEN", max_uses: nil, discount_type: "fixed", discount_value: 100)
    unlimited_order = create_pending_order(promo_code: unlimited.code)
    Commerce::OrderLifecycle.complete!(
      unlimited_order.order,
      payment: unlimited_order.payment,
      provider_amount_cents: unlimited_order.payment.amount_cents,
      provider_currency: "usd"
    )
    expect(unlimited.reload.current_uses).to eq(1)
  end
end

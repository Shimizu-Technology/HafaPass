require "rails_helper"
require "ostruct"

RSpec.describe "Stripe webhooks", type: :request do
  let(:organizer_profile) { create(:organizer_profile) }
  let(:event) { create(:event, :published, organizer_profile: organizer_profile) }
  let(:ticket_type) { create(:ticket_type, event: event, quantity_sold: 1) }
  let(:pricing_tier) do
    create(:pricing_tier, ticket_type: ticket_type, tier_type: :quantity_based, quantity_limit: 10, quantity_sold: 1)
  end

  before do
    allow(EmailService).to receive(:send_order_confirmation_async)
    allow(EmailService).to receive(:send_ticket_email_async)
    allow(EmailService).to receive(:send_refund_notification_async)
  end

  def post_stripe_event(type, object, event_id: "evt_test_#{SecureRandom.hex(4)}")
    post "/webhooks/stripe", params: {
      id: event_id,
      type: type,
      data: { object: object }
    }.to_json, headers: { "Content-Type" => "application/json" }
  end

  it "tags processing failures for the webhook alert and returns a retryable response" do
    error = StripeWebhookProcessor::ProcessingError.new("Processing failed")
    allow(StripeWebhookProcessor).to receive(:call).and_raise(error)
    allow(Sentry).to receive(:capture_exception)

    post_stripe_event("payment_intent.succeeded", { id: "pi_retry" })

    expect(response).to have_http_status(:internal_server_error)
    expect(Sentry).to have_received(:capture_exception).with(error,
      tags: { integration: "stripe_webhook", operation: "webhook_processing", area: "webhook" })
  end

  it "tags the request's Sentry scope with the webhook area before anything can fail" do
    allow(Sentry).to receive(:set_tags).and_call_original
    post_stripe_event("payment_intent.succeeded", { id: "pi_scope" })
    expect(Sentry).to have_received(:set_tags).with(area: "webhook")
  end

  def create_pending_checkout(intent_id: "pi_checkout", quantity: 1)
    allow(StripeService).to receive(:payment_enabled?).and_return(true)
    allow(StripeService).to receive(:create_payment_intent).and_return(
      OpenStruct.new(id: intent_id, client_secret: "#{intent_id}_secret",
        allowed_payment_method_types: ["card"], payment_method_types: ["card"])
    )
    Commerce::OrderCreator.call(
      event: event,
      line_items: [{ ticket_type_id: ticket_type.id, quantity: quantity }],
      buyer_email: "buyer@example.com",
      buyer_name: "Buyer"
    )
  end

  it "opens one early fraud warning exception per warning, alerts Sentry once and keeps refunds unblocked" do
    allow(Sentry).to receive(:capture_message)
    order = create(:order, event: event)
    payment = create(:payment, :succeeded, order: order, provider_payment_id: "pi_efw")
    object = { id: "issfr_efw", object: "radar.early_fraud_warning", payment_intent: payment.provider_payment_id,
      charge: "ch_efw", fraud_type: "made_with_stolen_card", actionable: true }

    2.times { post_stripe_event("radar.early_fraud_warning.created", object, event_id: "evt_efw_created") }
    expect(response).to have_http_status(:ok)
    post_stripe_event("radar.early_fraud_warning.updated", object.merge(actionable: false), event_id: "evt_efw_updated")
    expect(response).to have_http_status(:ok)

    issue = ReconciliationException.where(code: "early_fraud_warning").sole
    expect(issue).to have_attributes(order_id: order.id, payment_id: payment.id, status: "open")
    expect(issue.details).to include("warning_id" => "issfr_efw", "fraud_type" => "made_with_stolen_card",
      "actionable" => false, "charge_id" => "ch_efw", "last_event_type" => "radar.early_fraud_warning.updated")
    expect(WebhookEvent.where(provider_event_id: %w[evt_efw_created evt_efw_updated]).pluck(:status).uniq).to eq(["processed"])
    expect(Sentry).to have_received(:capture_message).with(/early fraud warning/, hash_including(level: :warning)).once
    expect(Commerce::RefundSafety::FINANCIAL_CODES).not_to include("early_fraud_warning")
    expect(Commerce::RefundSafety.finance_review_required?(order)).to be(false)
  end

  it "keeps one exception per early fraud warning when the created and updated events race" do
    allow(Sentry).to receive(:capture_message)
    order = create(:order, event: event)
    payment = create(:payment, :succeeded, order: order, provider_payment_id: "pi_efw_race")
    winner = create(:reconciliation_exception, order: order, payment: payment, code: "early_fraud_warning",
      details: { "warning_id" => "issfr_race", "actionable" => true })
    expect do
      create(:reconciliation_exception, order: order, payment: payment, code: "early_fraud_warning",
        details: { "warning_id" => "issfr_race" })
    end.to raise_error(ActiveRecord::RecordNotUnique)

    # The racing event looked before the winner committed, then lost the insert.
    lookups = 0
    allow_any_instance_of(StripeWebhookProcessor).to receive(:existing_early_fraud_warning).and_wrap_original do |original, id|
      lookups += 1
      lookups == 1 ? nil : original.call(id)
    end
    post_stripe_event("radar.early_fraud_warning.updated", { id: "issfr_race", payment_intent: "pi_efw_race",
      charge: "ch_race", fraud_type: "made_with_stolen_card", actionable: false }, event_id: "evt_efw_race")

    expect(response).to have_http_status(:ok)
    expect(ReconciliationException.where(code: "early_fraud_warning").sole).to eq(winner)
    expect(winner.reload.details).to include("actionable" => false, "fraud_type" => "made_with_stolen_card")
    expect(Sentry).not_to have_received(:capture_message)
  end

  it "still records an early fraud warning whose payment HåfaPass cannot match" do
    allow(Sentry).to receive(:capture_message)
    post_stripe_event("radar.early_fraud_warning.created", { id: "issfr_unknown", payment_intent: "pi_not_ours",
      charge: "ch_unknown", fraud_type: "unauthorized_use_of_card", actionable: true }, event_id: "evt_efw_unknown")
    expect(response).to have_http_status(:ok)
    expect(ReconciliationException.find_by!(code: "early_fraud_warning")).to have_attributes(order_id: nil, payment_id: nil)
    expect(Sentry).to have_received(:capture_message).with(/early fraud warning/, hash_including(extra: hash_including(payment_found: false)))
  end

  it "records scoped dispute opened, updated and won outcomes once per provider event" do
    order = create(:order, event: event)
    payment = create(:payment, :succeeded, order: order, provider_payment_id: "pi_audit_dispute")
    object = { id: "dp_audited", payment_intent: payment.provider_payment_id,
      amount: payment.amount_cents, currency: "usd", status: "needs_response", reason: "fraudulent" }
    [["created", "needs_response", "opened"], ["updated", "under_review", "updated"],
      ["closed", "won", "won"]].each do |kind, status, action|
      2.times { post_stripe_event("charge.dispute.#{kind}", object.merge(status: status), event_id: "evt_audited_#{kind}") }
      expect(response).to have_http_status(:ok)
      audit = AuditLog.where(action: "dispute.#{action}", auditable: Dispute.find_by!(provider_dispute_id: "dp_audited")).sole
      expect(audit).to have_attributes(source: "provider", outcome: "succeeded",
        organization_id: event.organization_id, event_id: event.id)
    end
    expect(Dispute.find_by!(provider_dispute_id: "dp_audited")).to be_won
  end

  it "rolls back a dispute when its audit fails and retries the receipt safely" do
    order = create(:order, event: event)
    payment = create(:payment, :succeeded, order: order, provider_payment_id: "pi_audit_dispute_rollback")
    object = { id: "dp_audit_rollback", payment_intent: payment.provider_payment_id,
      amount: payment.amount_cents, currency: "usd", status: "needs_response", reason: "fraudulent" }
    allow(AuditLogger).to receive(:record!).and_call_original
    allow(AuditLogger).to receive(:record!).with(hash_including(action: "dispute.opened"))
      .and_raise(ActiveRecord::RecordInvalid.new(AuditLog.new))
    post_stripe_event("charge.dispute.created", object, event_id: "evt_dispute_audit_rollback")
    expect(Dispute.find_by(provider_dispute_id: object[:id])).to be_nil
    expect(WebhookEvent.find_by!(provider_event_id: "evt_dispute_audit_rollback")).to be_failed
    allow(AuditLogger).to receive(:record!).and_call_original
    post_stripe_event("charge.dispute.created", object, event_id: "evt_dispute_audit_rollback")
    expect(response).to have_http_status(:ok)
    expect(AuditLog.where(action: "dispute.opened", auditable: Dispute.find_by!(provider_dispute_id: object[:id])).count).to eq(1)
  end

  it "deduplicates a dispute mutation when a receipt retries after the mutation committed" do
    order = create(:order, event: event)
    payment = create(:payment, :succeeded, order: order, provider_payment_id: "pi_dispute_receipt_retry")
    object = { id: "dp_receipt_retry", payment_intent: payment.provider_payment_id,
      amount: payment.amount_cents, currency: "usd", status: "under_review", reason: "fraudulent" }
    post_stripe_event("charge.dispute.updated", object, event_id: "evt_dispute_receipt_retry")
    expect(response).to have_http_status(:ok)
    # The mutation can commit before the receipt's final status is persisted.
    WebhookEvent.find_by!(provider_event_id: "evt_dispute_receipt_retry").update!(status: :failed)
    post_stripe_event("charge.dispute.updated", object, event_id: "evt_dispute_receipt_retry")
    expect(response).to have_http_status(:ok)
    dispute = Dispute.find_by!(provider_dispute_id: object[:id])
    expect(AuditLog.where(auditable: dispute).pluck(:action)).to eq(["dispute.updated"])
  end

  it "rejects unsigned webhooks outside development and test" do
    allow(Rails).to receive(:env).and_return(ActiveSupport::EnvironmentInquirer.new("production"))

    expect do
      post_stripe_event("payment_intent.succeeded", { id: "pi_unsigned" }, event_id: "evt_unsigned")
    end.not_to change(WebhookEvent, :count)

    expect(response).to have_http_status(:bad_request)
  end

  it "identifies a missing Stripe signature when the production secret is configured" do
    allow(Rails).to receive(:env).and_return(ActiveSupport::EnvironmentInquirer.new("production"))
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("STRIPE_WEBHOOK_SECRET").and_return("whsec_test")

    post_stripe_event("payment_intent.succeeded", { id: "pi_unsigned" }, event_id: "evt_missing_signature")

    expect(response).to have_http_status(:bad_request)
    expect(response.parsed_body).to eq("error" => "Stripe signature missing")
  end

  it "rejects an invalid Stripe signature before storing a receipt" do
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("STRIPE_WEBHOOK_SECRET").and_return("whsec_test")
    allow(Stripe::Webhook).to receive(:construct_event).and_raise(
      Stripe::SignatureVerificationError.new("bad signature", "sig")
    )

    expect do
      post "/webhooks/stripe", params: { id: "evt_bad_signature" }.to_json,
        headers: { "Content-Type" => "application/json", "Stripe-Signature" => "sig" }
    end.not_to change(WebhookEvent, :count)

    expect(response).to have_http_status(:bad_request)
  end

  describe "rejected deliveries are counted without storing a payload" do
    include ActiveSupport::Testing::TimeHelpers

    let(:stripe_header) { "t=1700000000,v1=#{'ab' * 32}" }

    around do |example|
      travel_to(Time.utc(2026, 12, 1, 12, 2, 0)) { example.run }
    end

    def counts = WebhookRejectionCount.pluck(:reason, :count).to_h

    def post_signed(header: stripe_header, body: { id: "evt_x" })
      post "/webhooks/stripe", params: body.to_json, headers: { "Content-Type" => "application/json", "Stripe-Signature" => header }
    end

    before do
      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with("STRIPE_WEBHOOK_SECRET").and_return("whsec_test")
    end

    it "counts a Stripe-shaped signature that fails verification as invalid_signature" do
      2.times do
        post_signed
        expect(response).to have_http_status(:bad_request)
      end
      Operations::WebhookRejections.flush!
      expect(counts).to eq("invalid_signature" => 2)
      expect(WebhookRejectionCount.pluck(:bucket_started_at).uniq.size).to eq(1)
    end

    it "counts garbage and missing signatures as noise, not as a wrong secret" do
      post_signed(header: "garbage")
      allow(Rails).to receive(:env).and_return(ActiveSupport::EnvironmentInquirer.new("production"))
      post "/webhooks/stripe", params: "{}", headers: { "Content-Type" => "application/json" }
      Operations::WebhookRejections.flush!
      expect(counts).to eq("signature_missing" => 2)
      expect(Operations::WebhookRejections.count(provider: "stripe", since: 1.hour.ago)).to eq(0)
    end

    it "applies the header-shape check on every branch: junk with no secret configured is noise, a Stripe-shaped header is not" do
      allow(ENV).to receive(:[]).with("STRIPE_WEBHOOK_SECRET").and_return(nil)
      allow(Rails).to receive(:env).and_return(ActiveSupport::EnvironmentInquirer.new("production"))
      post "/webhooks/stripe", params: "{}", headers: { "Content-Type" => "application/json" }
      post_signed(header: "not-a-stripe-header")
      Operations::WebhookRejections.flush!
      expect(counts).to eq("signature_missing" => 2)

      post_signed
      Operations::WebhookRejections.flush!
      expect(counts).to eq("signature_missing" => 2, "secret_missing" => 1)
    end

    it "counts a signed delivery for a mode with no configured secret, only when Stripe-shaped" do
      allow(ENV).to receive(:[]).with("STRIPE_LIVE_WEBHOOK_SECRET").and_return(nil)
      post_signed(body: { id: "evt_live", livemode: true })
      post_signed(header: "xyz", body: { id: "evt_live2", livemode: true })
      Operations::WebhookRejections.flush!
      expect(counts).to eq("secret_missing" => 1, "signature_missing" => 1)
    end

    it "still answers 400 when counting itself fails" do
      allow(WebhookRejectionCount).to receive(:upsert_all).and_raise(ActiveRecord::StatementInvalid, "down")
      post_signed
      expect(response).to have_http_status(:bad_request)
      expect(response.parsed_body).to eq("error" => "Invalid signature")
    end

    it "spends at most one database write on a flood of junk, so valid deliveries keep their capacity" do
      allow(WebhookRejectionCount).to receive(:upsert_all).and_call_original
      30.times { post_signed }
      expect(WebhookRejectionCount).to have_received(:upsert_all).once
      Operations::WebhookRejections.flush!
      expect(WebhookRejectionCount.sum(:count)).to eq(30)
    end

    it "stores no receipt, payload or header with the count" do
      post_signed(body: { id: "evt_secret_looking", card: "4242" })
      Operations::WebhookRejections.flush!
      expect(WebhookEvent.count).to eq(0)
      expect(WebhookRejectionCount.first.attributes.values.join).not_to match(/evt_|4242|v1=/)
    end
  end

  describe "test and live signing secrets" do
    def signed_post(secret, livemode:, event_id:)
      timestamp = Time.current.to_i
      body = { id: event_id, type: "customer.created", created: timestamp, data: { object: { id: "cus_1" } } }
      body[:livemode] = livemode unless livemode.nil?
      payload = body.to_json
      signature = OpenSSL::HMAC.hexdigest("SHA256", secret, "#{timestamp}.#{payload}")
      post "/webhooks/stripe", params: payload,
        headers: { "Content-Type" => "application/json", "Stripe-Signature" => "t=#{timestamp},v1=#{signature}" }
    end

    before do
      allow(Rails).to receive(:env).and_return(ActiveSupport::EnvironmentInquirer.new("production"))
      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with("STRIPE_WEBHOOK_SECRET").and_return("whsec_test_endpoint")
      allow(ENV).to receive(:[]).with("STRIPE_LIVE_WEBHOOK_SECRET").and_return("whsec_live_endpoint")
    end

    it "verifies live events with the live secret and test events with the test secret" do
      signed_post("whsec_live_endpoint", livemode: true, event_id: "evt_live_signed")
      expect(response).to have_http_status(:ok)
      signed_post("whsec_test_endpoint", livemode: false, event_id: "evt_test_signed")
      expect(response).to have_http_status(:ok)

      expect(WebhookEvent.where(provider_event_id: %w[evt_live_signed evt_test_signed]).count).to eq(2)
      expect(WebhookEvent.find_by!(provider_event_id: "evt_live_signed").payload).to include("livemode" => true)
    end

    it "rejects a live event signed with the test secret" do
      expect do
        signed_post("whsec_test_endpoint", livemode: true, event_id: "evt_live_forged")
      end.not_to change(WebhookEvent, :count)
      expect(response).to have_http_status(:bad_request)
      expect(response.parsed_body).to eq("error" => "Invalid signature")
    end

    it "rejects a signed live event when only the test secret is configured" do
      allow(ENV).to receive(:[]).with("STRIPE_LIVE_WEBHOOK_SECRET").and_return(nil)
      allow(Rails).to receive(:env).and_return(ActiveSupport::EnvironmentInquirer.new("development"))

      signed_post("whsec_test_endpoint", livemode: true, event_id: "evt_live_without_secret")
      expect(response).to have_http_status(:bad_request)
      expect(response.parsed_body).to eq("error" => "Webhook secret not configured for this Stripe mode")
    end

    it "tries both secrets when the event does not state its mode" do
      signed_post("whsec_test_endpoint", livemode: nil, event_id: "evt_modeless")
      expect(response).to have_http_status(:ok)
    end
  end

  it "releases ticket type and pricing tier inventory when payment fails" do
    order = create(:order, :pending, event: event, stripe_payment_intent_id: "pi_failed")
    ticket = create(:ticket, order: order, event: event, ticket_type: ticket_type, pricing_tier: pricing_tier)

    post_stripe_event("payment_intent.payment_failed", { id: "pi_failed" })

    expect(response).to have_http_status(:ok)
    expect(order.reload).to be_cancelled
    expect(ticket.reload).to be_cancelled
    expect(ticket_type.reload.quantity_sold).to eq(0)
    expect(pricing_tier.reload.quantity_sold).to eq(0)
  end

  it "records reconciliation instead of guessing allocations for a legacy order without item snapshots" do
    order = create(:order, event: event, total_cents: 5250, stripe_payment_intent_id: "pi_refunded")
    create(:ticket, order: order, event: event, ticket_type: ticket_type, pricing_tier: pricing_tier)

    post_stripe_event("charge.refunded", { payment_intent: "pi_refunded", amount_refunded: 5250,
      refunds: { data: [{ id: "re_legacy", status: "succeeded" }] } })

    expect(response).to have_http_status(:ok)
    expect(order.reload).to be_completed
    expect(order.reconciliation_exceptions).to exist(code: "refund_missing_order_item_ledger")
  end

  it "stores, normalizes, and idempotently processes a successful payment event" do
    checkout = create_pending_checkout
    payload = { id: "pi_checkout", amount: checkout.payment.amount_cents, amount_received: checkout.payment.amount_cents,
                currency: "usd", status: "succeeded" }

    expect do
      post_stripe_event("payment_intent.succeeded", payload, event_id: "evt_success_once")
    end.to change(WebhookEvent, :count).by(1)
      .and change(PaymentEvent, :count).by(1)
      .and change(Ticket, :count).by(1)

    expect(response).to have_http_status(:ok)
    expect(checkout.order.reload).to be_completed
    expect(WebhookEvent.last.payload.dig("data", "object", "id")).to eq("pi_checkout")

    expect do
      post_stripe_event("payment_intent.succeeded", payload, event_id: "evt_success_once")
    end.not_to change { [WebhookEvent.count, PaymentEvent.count, Ticket.count] }
    expect(response).to have_http_status(:ok)
  end

  it "ignores a late failure after success but retains both provider events" do
    checkout = create_pending_checkout(intent_id: "pi_out_of_order")
    post_stripe_event(
      "payment_intent.succeeded",
      { id: "pi_out_of_order", amount_received: checkout.payment.amount_cents, currency: "usd" },
      event_id: "evt_success_first"
    )
    post_stripe_event(
      "payment_intent.payment_failed",
      { id: "pi_out_of_order", amount: checkout.payment.amount_cents, currency: "usd" },
      event_id: "evt_failure_late"
    )

    expect(response).to have_http_status(:ok)
    expect(checkout.order.reload).to be_completed
    expect(checkout.payment.reload).to be_succeeded
    expect(checkout.payment.payment_events.count).to eq(2)
  end

  it "quarantines a late success after failure and released inventory" do
    checkout = create_pending_checkout(intent_id: "pi_late_success")
    post_stripe_event(
      "payment_intent.payment_failed",
      { id: "pi_late_success", amount: checkout.payment.amount_cents, currency: "usd" },
      event_id: "evt_failure_first"
    )
    expect(checkout.order.reload).to be_cancelled

    post_stripe_event(
      "payment_intent.succeeded",
      { id: "pi_late_success", amount_received: checkout.payment.amount_cents, currency: "usd" },
      event_id: "evt_success_late"
    )

    expect(response).to have_http_status(:ok)
    expect(checkout.order.reload).to be_cancelled
    expect(checkout.payment.reload).to be_succeeded
    expect(checkout.order.reconciliation_exceptions).to exist(code: "late_payment_success_after_inventory_release")
    expect(checkout.order.tickets).to be_empty
  end

  describe "a payment that succeeds after its hold lapsed" do
    include ActiveJob::TestHelper

    let(:refund_calls) { [] }

    before do
      SiteSetting.instance.update!(payment_mode: "test")
      allow(StripeService).to receive(:card_only_intent?).and_return(true)
      allow(StripeService).to receive(:refund_payment) do |intent_id, amount_cents:, reason:, idempotency_key:, payment:|
        refund_calls << idempotency_key
        OpenStruct.new(id: "re_#{refund_calls.length}", status: "succeeded", amount: amount_cents, currency: "usd",
          payment_intent: intent_id, metadata: { "hafapass_refund_key" => idempotency_key })
      end
      allow(Sentry).to receive(:capture_message)
      allow(Sentry).to receive(:capture_exception)
    end

    def lapsed_checkout(intent_id, quantity: 1)
      checkout = create_pending_checkout(intent_id: intent_id, quantity: quantity)
      expect(checkout.payment.provider_environment).to eq("test")
      checkout.order.update_columns(expires_at: 1.minute.ago)
      checkout.order.inventory_holds.update_all(expires_at: 1.minute.ago)
      checkout
    end

    def succeed!(checkout, event_id:, amount: checkout.payment.amount_cents)
      post_stripe_event("payment_intent.succeeded", { id: checkout.payment.provider_payment_id, amount: amount,
        amount_received: amount, currency: "usd", status: "succeeded" }, event_id: event_id)
      expect(response).to have_http_status(:ok)
    end

    it "fulfils the order from the signed webhook when the inventory is still free, and expiry then changes nothing" do
      checkout = lapsed_checkout("pi_late_free", quantity: 2)

      succeed!(checkout, event_id: "evt_late_free")

      expect(checkout.order.reload).to be_completed
      expect(checkout.order.tickets.where(status: :issued).count).to eq(2)
      expect(AuditLog.find_by!(auditable: checkout.order, action: "order.completed").metadata).to include("late_completion" => true)
      expect(Commerce::OrderLifecycle.expire!(checkout.order)).to be(false)
      ExpireInventoryHoldsJob.perform_now
      expect(checkout.order.reload).to be_completed
      expect(ReconciliationException.where(order: checkout.order)).to be_empty
    end

    it "does not fulfil a late webhook whose amount differs" do
      checkout = lapsed_checkout("pi_late_short")
      succeed!(checkout, event_id: "evt_late_short", amount: checkout.payment.amount_cents - 1)
      expect(checkout.order.reload.tickets).to be_empty
      expect(checkout.order.reconciliation_exceptions.pluck(:code)).to eq(["payment_amount_mismatch"])
    end

    it "releases and refunds once when the inventory was resold, even if the success is reported twice",
      repayment_submitter: :active do
      checkout = lapsed_checkout("pi_late_resold", quantity: 2)
      ticket_type.update_columns(quantity_available: 2, quantity_sold: 1)

      expect { succeed!(checkout, event_id: "evt_late_resold") }.to have_enqueued_job(LateCaptureRefundJob).once
      expect(checkout.order.reload).to be_expired
      expect { succeed!(checkout, event_id: "evt_late_resold_again") }.not_to have_enqueued_job(LateCaptureRefundJob)
      expect(checkout.order.reconciliation_exceptions.pluck(:code)).to eq(["late_payment_success_after_hold_expiry"])

      perform_enqueued_jobs
      expect(refund_calls).to eq(["late-capture:payment:#{checkout.payment.id}:op:1"])
      expect(checkout.order.reload).to be_refunded
    end

    it "refunds a payment that succeeded while expiry was cancelling it, despite the failed cancel",
      repayment_submitter: :active do
      checkout = lapsed_checkout("pi_late_cancel_race")
      # Expiry sees the payment still in progress, then the buyer's payment
      # succeeds before the cancel reaches Stripe, so the cancel is refused.
      allow(StripeService).to receive(:retrieve_payment_intent).and_return(OpenStruct.new(
        id: checkout.payment.provider_payment_id, status: "requires_action", amount_received: 0, currency: "usd", livemode: false))
      allow(StripeService).to receive(:cancel_payment_intent)
        .and_raise(Stripe::InvalidRequestError.new("This PaymentIntent's status is succeeded", nil))

      ExpireInventoryHoldsJob.perform_now

      expect(checkout.order.reload).to be_expired
      cancel_failure = checkout.order.reconciliation_exceptions.find_by!(code: "provider_payment_cancel_failed")
      expect(Commerce::RefundSafety.finance_review_required?(checkout.order)).to be(true)

      expect { succeed!(checkout, event_id: "evt_late_after_cancel") }.to have_enqueued_job(LateCaptureRefundJob)
      perform_enqueued_jobs

      expect(refund_calls).to eq(["late-capture:payment:#{checkout.payment.id}:op:1"])
      expect(checkout.order.reload).to be_refunded
      expect(checkout.payment.reload).to be_refunded
      # Processing-fee lookups are separate, nonfinancial follow-up work.
      expect(checkout.order.reconciliation_exceptions.open.where(code: Commerce::RefundSafety::FINANCIAL_CODES)).to be_empty
      expect(cancel_failure.reload).to be_resolved
      expect(checkout.order.tickets).to be_empty
    end

    it "still blocks the late-capture refund on a failed cancel for a different payment" do
      checkout = lapsed_checkout("pi_late_other_cancel")
      ticket_type.update_columns(quantity_available: 1, quantity_sold: 1)
      other = checkout.order.payments.create!(provider: "stripe", provider_environment: "test", provider_payment_id: "pi_other",
        idempotency_key: "other:#{checkout.order.id}", amount_cents: 100, currency: "usd", status: :cancelled)
      create(:reconciliation_exception, order: checkout.order, payment: other, code: "provider_payment_cancel_failed")

      succeed!(checkout, event_id: "evt_late_other_cancel")
      expect { perform_enqueued_jobs }.not_to raise_error

      expect(refund_calls).to be_empty
      expect(checkout.order.reconciliation_exceptions.open.where(code: Commerce::RefundSafety::FINANCIAL_CODES).pluck(:code))
        .to contain_exactly("provider_payment_cancel_failed", "late_payment_success_after_hold_expiry")
    end
  end

  it "keeps a mismatched provider amount pending and opens reconciliation" do
    checkout = create_pending_checkout(intent_id: "pi_mismatch")
    post_stripe_event(
      "payment_intent.succeeded",
      { id: "pi_mismatch", amount_received: checkout.payment.amount_cents + 500, currency: "usd" },
      event_id: "evt_mismatch"
    )

    expect(response).to have_http_status(:ok)
    expect(checkout.order.reload).to be_pending
    expect(checkout.order.reconciliation_exceptions).to exist(code: "payment_amount_mismatch")
  end

  it "reconciles a provider-side full refund into additive ledger records" do
    checkout = create_pending_checkout(intent_id: "pi_provider_refund")
    post_stripe_event(
      "payment_intent.succeeded",
      { id: "pi_provider_refund", amount_received: checkout.payment.amount_cents, currency: "usd" },
      event_id: "evt_paid_for_refund"
    )

    post_stripe_event(
      "charge.refunded",
      { id: "ch_refunded", payment_intent: "pi_provider_refund", amount_refunded: checkout.payment.amount_cents,
        currency: "usd", refunds: { data: [{ id: "re_actual_provider_refund", status: "succeeded", amount: checkout.payment.amount_cents, currency: "usd" }] } },
      event_id: "evt_provider_refund"
    )

    expect(response).to have_http_status(:ok)
    expect(checkout.order.reload).to be_refunded
    expect(checkout.order.refunds.succeeded.sum(:amount_cents)).to eq(checkout.order.total_cents)
    expect(checkout.order.refunds.succeeded.last.provider_refund_id).to eq("re_actual_provider_refund")
    expect(checkout.order.tickets.reload).to all(be_cancelled)
  end

  it "suspends ticket access during a dispute and restores it when the dispute is won" do
    checkout = create_pending_checkout(intent_id: "pi_disputed_won")
    post_stripe_event(
      "payment_intent.succeeded",
      { id: "pi_disputed_won", amount_received: checkout.payment.amount_cents, currency: "usd" },
      event_id: "evt_disputed_payment"
    )

    dispute = { id: "dp_won", payment_intent: "pi_disputed_won", amount: checkout.payment.amount_cents,
                currency: "usd", reason: "fraudulent", status: "needs_response" }
    post_stripe_event("charge.dispute.created", dispute, event_id: "evt_dispute_open")

    expect(checkout.order.reload.ticket_access_blocked?).to be(true)
    expect(checkout.order.tickets.first).to be_issued

    post_stripe_event("charge.dispute.closed", dispute.merge(status: "won"), event_id: "evt_dispute_won")

    expect(Dispute.find_by(provider_dispute_id: "dp_won")).to be_won
    expect(checkout.order.reload.ticket_access_blocked?).to be(false)

    post_stripe_event(
      "charge.dispute.updated",
      dispute.merge(status: "needs_response"),
      event_id: "evt_dispute_stale_update"
    )

    expect(Dispute.find_by(provider_dispute_id: "dp_won")).to be_won
    expect(checkout.order.reload.ticket_access_blocked?).to be(false)
  end

  it "revokes tickets and releases inventory when a dispute is lost, idempotently" do
    checkout = create_pending_checkout(intent_id: "pi_disputed_lost")
    post_stripe_event(
      "payment_intent.succeeded",
      { id: "pi_disputed_lost", amount_received: checkout.payment.amount_cents, currency: "usd" },
      event_id: "evt_lost_payment"
    )
    ticket = checkout.order.reload.tickets.first
    old_scan = ticket.scan_credential
    sold_before = ticket_type.reload.quantity_sold
    dispute = { id: "dp_lost", payment_intent: "pi_disputed_lost", amount: checkout.payment.amount_cents,
                currency: "usd", reason: "fraudulent", status: "lost" }

    post_stripe_event("charge.dispute.closed", dispute, event_id: "evt_dispute_lost")

    expect(response).to have_http_status(:ok)
    expect(ticket.reload).to be_cancelled
    expect(ticket_type.reload.quantity_sold).to eq(sold_before - 1)
    expect(TicketCredential.find_scan(old_scan)).to be_nil
    audit = AuditLog.find_by!(action: "dispute.lost", auditable: Dispute.find_by!(provider_dispute_id: "dp_lost"))
    expect(audit).to have_attributes(source: "provider", outcome: "succeeded",
      organization_id: event.organization_id, event_id: event.id)

    expect do
      post_stripe_event("charge.dispute.closed", dispute, event_id: "evt_dispute_lost")
    end.not_to change { ticket_type.reload.quantity_sold }
    expect(AuditLog.where(action: "dispute.lost", auditable: audit.auditable).count).to eq(1)
  end

  it "recognizes a signed lost dispute without releasing previously admitted capacity after Undo" do
    configure_signed_inventory_test_context
    checkout = create_pending_checkout(intent_id: "pi_retained_dispute", quantity: 2)
    expect(checkout.payment.provider_environment).to eq("test")
    expect(checkout.payment.provider_platform_account_id).to eq("acct_syntheticinventory")
    post_stripe_event("payment_intent.succeeded",
      { id: "pi_retained_dispute", amount_received: checkout.payment.amount_cents, currency: "usd" })
    used, unused = checkout.order.reload.tickets.order(:id).to_a
    used.check_in!
    used.reverse_check_in!
    sold = ticket_type.reload.quantity_sold
    object = { id: "dp_retained_dispute", payment_intent: "pi_retained_dispute",
      amount: checkout.payment.amount_cents, currency: "usd", reason: "fraudulent", status: "lost" }
    signed_inventory_reversal_event("charge.dispute.closed", object, "evt_retained_dispute")

    expect(response).to have_http_status(:ok)
    expect(checkout.order.reconciliation_exceptions.pluck(:code))
      .to match_array(%w[stripe_fee_adjustment_review_required admitted_inventory_retained])
    lost = Dispute.find_by!(provider_dispute_id: object[:id])
    expect(lost).to be_lost
    expect(used.reload).to be_issued
    expect(used.inventory_retention).to have_attributes(dispute_id: lost.id, refund_id: nil)
    expect(unused.reload).to be_cancelled
    expect(ticket_type.reload.quantity_sold).to eq(sold - 1)
    expect(used).not_to be_admission_allowed
    expect(WebhookEvent.find_by!(provider_event_id: "evt_retained_dispute")).to be_processed
    expect do
      signed_inventory_reversal_event("charge.dispute.closed", object, "evt_retained_dispute_retry")
    end.not_to change(TicketInventoryRetention, :count)
    expect(ticket_type.reload.quantity_sold).to eq(sold - 1)
  end

  it "recognizes a signed unknown whole-order refund and retains the admitted ticket exactly once" do
    configure_signed_inventory_test_context
    checkout = create_pending_checkout(intent_id: "pi_retained_refund")
    expect(checkout.payment.provider_environment).to eq("test")
    expect(checkout.payment.provider_platform_account_id).to eq("acct_syntheticinventory")
    post_stripe_event("payment_intent.succeeded",
      { id: "pi_retained_refund", amount_received: checkout.payment.amount_cents, currency: "usd" })
    ticket = checkout.order.reload.tickets.first
    ticket.check_in!
    sold = ticket_type.reload.quantity_sold
    allow(StripeService).to receive(:refund_payment).and_raise(Stripe::APIConnectionError.new("Synthetic lost response"))
    expect do
      Commerce::RefundCreator.call(order: checkout.order, amount_cents: checkout.order.total_cents,
        idempotency_key: "retained-refund-original")
    end.to raise_error(Commerce::RefundCreator::RefundError, /unknown/)
    refund = checkout.order.refunds.find_by!(idempotency_key: "retained-refund-original")
    object = { id: "re_retained_refund", payment_intent: "pi_retained_refund",
      metadata: { hafapass_refund_key: refund.idempotency_key }, amount: refund.amount_cents, currency: "usd", status: "succeeded" }
    signed_inventory_reversal_event("refund.updated", object, "evt_retained_refund")

    expect(response).to have_http_status(:ok)
    expect(checkout.order.reconciliation_exceptions.pluck(:code))
      .to match_array(%w[stripe_fee_adjustment_review_required admitted_inventory_retained])
    expect(refund.reload).to be_succeeded
    expect(refund.provider_refund_id).to eq(object[:id])
    expect(checkout.order.reload).to be_refunded
    expect(checkout.payment.reload).to be_refunded
    expect(ticket.reload).to be_checked_in
    expect(ticket.inventory_retention.refund_id).to eq(refund.id)
    expect(ticket_type.reload.quantity_sold).to eq(sold)
    expect do
      signed_inventory_reversal_event("refund.updated", object, "evt_retained_refund_retry")
    end.not_to change(TicketInventoryRetention, :count)
    expect(ticket_type.reload.quantity_sold).to eq(sold)
  end

  def signed_inventory_reversal_event(type, object, event_id)
    secret = "whsec_synthetic_inventory_retention"
    allow(ENV).to receive(:[]).with("STRIPE_WEBHOOK_SECRET").and_return(secret)
    timestamp = Time.current.to_i
    payload = { id: event_id, type: type, livemode: false, created: timestamp, data: { object: object } }.to_json
    signature = OpenSSL::HMAC.hexdigest("SHA256", secret, "#{timestamp}.#{payload}")
    post "/webhooks/stripe", params: payload,
      headers: { "Content-Type" => "application/json", "Stripe-Signature" => "t=#{timestamp},v1=#{signature}" }
  end

  def configure_signed_inventory_test_context
    # A controlled SDK account-read response supplies a coherent test context.
    # Signature verification and local financial/inventory transitions are real;
    # these tests are not hosted or actual-provider acceptance.
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("STRIPE_TEST_SECRET_KEY").and_return("sk_test_synthetic_inventory")
    allow(ENV).to receive(:[]).with("STRIPE_TEST_PLATFORM_ACCOUNT_ID").and_return("acct_syntheticinventory")
    SiteSetting.instance.update!(payment_mode: "test")
    accounts = double(retrieve_current: OpenStruct.new(id: "acct_syntheticinventory"))
    allow(Stripe::StripeClient).to receive(:new).with("sk_test_synthetic_inventory")
      .and_return(double(v1: double(accounts: accounts)))
  end

  it "does not treat a closed warning inquiry as a lost chargeback" do
    checkout = create_pending_checkout(intent_id: "pi_warning_closed")
    post_stripe_event(
      "payment_intent.succeeded",
      { id: "pi_warning_closed", amount_received: checkout.payment.amount_cents, currency: "usd" },
      event_id: "evt_warning_payment"
    )
    ticket = checkout.order.reload.tickets.first

    post_stripe_event(
      "charge.dispute.closed",
      { id: "dp_warning", payment_intent: "pi_warning_closed", amount: checkout.payment.amount_cents,
        currency: "usd", reason: "fraudulent", status: "warning_closed" },
      event_id: "evt_warning_closed"
    )

    expect(Dispute.find_by(provider_dispute_id: "dp_warning")).to be_won
    expect(ticket.reload).to be_issued
    expect(checkout.order.reload.ticket_access_blocked?).to be(false)
  end
  it "reconciles a pending refund by operation ID and ignores later pending callbacks" do
    checkout = create_pending_checkout(intent_id: "pi_async_refund")
    post_stripe_event("payment_intent.succeeded", { id: "pi_async_refund", amount_received: checkout.payment.amount_cents, currency: "usd" })
    allow(StripeService).to receive(:refund_payment).and_return(OpenStruct.new(id: "re_async", status: "pending"))
    refund = Commerce::RefundCreator.call(order: checkout.order, amount_cents: checkout.payment.amount_cents)
    payload = { id: "re_async", payment_intent: "pi_async_refund", amount: refund.amount_cents, currency: "usd", status: "succeeded" }
    post_stripe_event("refund.updated", payload)
    expect(response).to have_http_status(:ok)
    expect(refund.reload).to be_succeeded
    expect(checkout.order.reload).to be_refunded
    expect(checkout.order.tickets.reload).to all(be_cancelled)
    post_stripe_event("refund.updated", payload.merge(status: "pending"))
    expect(refund.reload).to be_succeeded
    expect(refund.refund_items.sum(:amount_cents)).to eq(refund.amount_cents)
    expect(StripeService).to have_received(:refund_payment).once
  end

  it "does not treat a charge refund aggregate containing a pending operation as succeeded" do
    checkout = create_pending_checkout(intent_id: "pi_charge_pending")
    post_stripe_event("payment_intent.succeeded", { id: "pi_charge_pending", amount_received: checkout.payment.amount_cents, currency: "usd" })
    allow(StripeService).to receive(:refund_payment).and_return(OpenStruct.new(id: "re_charge_pending", status: "pending"))
    refund = Commerce::RefundCreator.call(order: checkout.order, amount_cents: checkout.payment.amount_cents)
    post_stripe_event("charge.refunded", { id: "ch_pending", payment_intent: "pi_charge_pending", amount_refunded: refund.amount_cents,
      refunds: { data: [{ id: "re_charge_pending", payment_intent: "pi_charge_pending", amount: refund.amount_cents, currency: "usd", status: "pending" }] } })
    expect(refund.reload).to be_pending
    expect(checkout.order.reload).to be_completed
  end

  it "rolls back a lost dispute if ticket revocation fails and completes on replay" do
    checkout = create_pending_checkout(intent_id: "pi_lost_retry", quantity: 2)
    post_stripe_event("payment_intent.succeeded", { id: "pi_lost_retry", amount_received: checkout.payment.amount_cents, currency: "usd" })
    ticket = checkout.order.tickets.first
    sold = ticket_type.reload.quantity_sold
    payload = { id: "evt_lost_retry", type: "charge.dispute.closed", data: { object: { id: "dp_retry", payment_intent: "pi_lost_retry",
      amount: checkout.payment.amount_cents, currency: "usd", status: "lost" } } }
    provider_event = Stripe::Event.construct_from(payload)
    updates = 0
    allow_any_instance_of(Ticket).to receive(:update!).and_wrap_original do |original, *args|
      updates += 1
      raise StandardError, "injected ticket failure" if updates == 2
      original.call(*args)
    end
    expect { StripeWebhookProcessor.call(event: provider_event, payload: payload) }.to raise_error(StandardError, /injected/)
    expect(Dispute.find_by(provider_dispute_id: "dp_retry")).to be_nil
    expect(ticket.reload).to be_issued
    expect(ticket_type.reload.quantity_sold).to eq(sold)
    allow_any_instance_of(Ticket).to receive(:update!).and_call_original
    StripeWebhookProcessor.call(event: provider_event, payload: payload)
    expect(ticket.reload).to be_cancelled
    expect(Dispute.find_by!(provider_dispute_id: "dp_retry")).to be_lost
    expect(checkout.order.tickets.reload).to all(be_cancelled)
    expect(ticket_type.reload.quantity_sold).to eq(sold - 2)
  end
  it "binds a callback received after a lost response using provider operation metadata" do
    checkout = create_pending_checkout(intent_id: "pi_lost_response")
    post_stripe_event("payment_intent.succeeded", { id: "pi_lost_response", amount_received: checkout.payment.amount_cents, currency: "usd" })
    allow(StripeService).to receive(:refund_payment).and_raise(Stripe::APIConnectionError, "response lost")
    expect { Commerce::RefundCreator.call(order: checkout.order, amount_cents: 1000, idempotency_key: "lost-response-key") }
      .to raise_error(Commerce::RefundCreator::RefundError, /unknown/)
    refund = checkout.order.refunds.last
    post_stripe_event("refund.updated", { id: "re_lost_response", payment_intent: "pi_lost_response", amount: 1000,
      currency: "usd", status: "succeeded", metadata: { hafapass_refund_key: "lost-response-key" } })
    expect(refund.reload).to be_succeeded
    expect(refund.provider_refund_id).to eq("re_lost_response")
    expect(checkout.order.refunds.count).to eq(1)
  end

  it "applies matching pending operations independently when callbacks arrive in reverse order" do
    checkout = create_pending_checkout(intent_id: "pi_reverse_refunds")
    post_stripe_event("payment_intent.succeeded", { id: "pi_reverse_refunds", amount_received: checkout.payment.amount_cents, currency: "usd" })
    allow(StripeService).to receive(:refund_payment).and_return(OpenStruct.new(id: "re_first", status: "pending"), OpenStruct.new(id: "re_second", status: "pending"))
    first = Commerce::RefundCreator.call(order: checkout.order, amount_cents: 1000, idempotency_key: "first-operation")
    second = Commerce::RefundCreator.call(order: checkout.order, amount_cents: 1000, idempotency_key: "second-operation")
    payload = { payment_intent: "pi_reverse_refunds", amount: 1000, currency: "usd", status: "succeeded" }
    post_stripe_event("refund.updated", payload.merge(id: "re_second"))
    expect(first.reload).to be_pending
    expect(second.reload).to be_succeeded
    post_stripe_event("refund.updated", payload.merge(id: "re_first"))
    expect(first.reload).to be_succeeded
    expect(checkout.order.reload.refunded_cents).to eq(2000)
  end
  it "keeps a failed asynchronous refund unpaid and quarantines a contradictory success" do
    checkout = create_pending_checkout(intent_id: "pi_async_failed")
    post_stripe_event("payment_intent.succeeded", { id: "pi_async_failed", amount_received: checkout.payment.amount_cents, currency: "usd" })
    allow(StripeService).to receive(:refund_payment).and_return(OpenStruct.new(id: "re_async_failed", status: "pending"))
    refund = Commerce::RefundCreator.call(order: checkout.order, tickets: [checkout.order.tickets.first])
    payload = { id: "re_async_failed", payment_intent: "pi_async_failed", amount: refund.amount_cents, currency: "usd", status: "failed" }
    post_stripe_event("refund.failed", payload)
    expect(refund.reload).to be_failed
    expect(refund.refund_tickets.active).to be_empty
    expect(refund.refund_tickets.count).to eq(1)
    expect(checkout.order.reload).to be_completed
    expect(checkout.order.tickets.reload).to all(be_issued)
    post_stripe_event("refund.updated", payload.merge(status: "succeeded"))
    expect(refund.reload).to be_failed
    expect(checkout.order.reconciliation_exceptions).to exist(code: "refund_terminal_status_conflict")
    expect(AuditLog.find_by!(auditable: refund, action: "refund.provider_result_conflict")).to have_attributes(
      source: "provider", outcome: "unknown", organization_id: event.organization_id, event_id: event.id)
  end

  [true, false].each do |includes_operation_amount|
    it "reconciles charge totals per captured payment when operation amounts are #{includes_operation_amount ? 'included' : 'absent'}" do
      checkout = create_pending_checkout(intent_id: "pi_multi_first")
      post_stripe_event("payment_intent.succeeded", { id: "pi_multi_first",
        amount_received: checkout.payment.amount_cents, currency: "usd" })
      second_payment = create(:payment, :succeeded, order: checkout.order,
        amount_cents: checkout.payment.amount_cents, provider_payment_id: "pi_multi_second")
      first_operation = { id: "re_multi_first", amount: 500, currency: "usd", status: "succeeded" }
      post_stripe_event("charge.refunded", { id: "ch_multi_first", payment_intent: "pi_multi_first",
        amount_refunded: 500, currency: "usd", refunds: { data: [first_operation] } })
      expect(response).to have_http_status(:ok)

      second_operation = { id: "re_multi_second", status: "succeeded" }
      second_operation.merge!(amount: 750, currency: "usd") if includes_operation_amount
      post_stripe_event("charge.refunded", { id: "ch_multi_second", payment_intent: "pi_multi_second",
        amount_refunded: 750, currency: "usd", refunds: { data: [second_operation] } })

      expect(response).to have_http_status(:ok)
      expect(checkout.payment.reload.refunds.succeeded.sum(:amount_cents)).to eq(500)
      unless includes_operation_amount
        expect(second_payment.reload.refunds).to be_empty
        expect(checkout.order.reconciliation_exceptions).to exist(code: "refund_aggregate_requires_reconciliation")
        expect(RefundReconciliationQueue.new(event_id: checkout.order.event_id).entries).to include(include(type: "exception"))
        next
      end
      # The second payment's refund is recorded on that payment, but it does
      # not own the sale (the first payment fulfilled it), so the sale's
      # balance, items and status are untouched and its sale effects wait
      # for ownership evidence (A1-R1 review finding 1).
      expect(second_payment.reload.refunds.succeeded.sum(:amount_cents)).to eq(750)
      expect(second_payment).to be_partially_refunded
      expect(checkout.order.reload.fulfilled_by_payment_id).to eq(checkout.payment.id)
      expect(checkout.order.refunded_cents).to eq(500)
      expect(checkout.order.refunds.succeeded.sum(:amount_cents)).to eq(1250)
      expect(checkout.order.refunds.joins(:refund_items).sum("refund_items.amount_cents")).to eq(500)
      expect(checkout.order.reconciliation_exceptions.pluck(:code).uniq)
        .to contain_exactly("stripe_fee_adjustment_review_required", "never_fulfilled_sale_effects_held")
      hold = checkout.order.reconciliation_exceptions.find_by!(code: "never_fulfilled_sale_effects_held")
      expect(hold.details).to include("source_type" => "Refund", "payment_id" => second_payment.id,
        "reason" => "not_fulfilling_payment")
    end
  end

  it "ignores an older charge snapshot of exactly matching booked refunds after newer refunds succeeded" do
    checkout = create_pending_checkout(intent_id: "pi_delayed_charge_refunds")
    post_stripe_event("payment_intent.succeeded", { id: "pi_delayed_charge_refunds",
      amount_received: checkout.payment.amount_cents, currency: "usd" })
    allow(StripeService).to receive(:refund_payment).and_return(
      OpenStruct.new(id: "re_delayed_first", status: "succeeded"),
      OpenStruct.new(id: "re_delayed_second", status: "succeeded")
    )
    2.times { |i| Commerce::RefundCreator.call(order: checkout.order, amount_cents: 500, idempotency_key: "delayed-#{i}") }
    first_operation = { id: "re_delayed_first", amount: 500, currency: "usd", status: "succeeded" }
    second_operation = first_operation.merge(id: "re_delayed_second")
    post_stripe_event("charge.refunded", { id: "ch_delayed", payment_intent: "pi_delayed_charge_refunds",
      amount_refunded: 1000, currency: "usd", refunds: { data: [first_operation, second_operation] } })
    expect(response).to have_http_status(:ok)

    expect do
      post_stripe_event("charge.refunded", { id: "ch_delayed", payment_intent: "pi_delayed_charge_refunds",
        amount_refunded: 500, currency: "usd", refunds: { data: [first_operation] } })
    end.not_to change { [Refund.count, RefundItem.count] }

    expect(response).to have_http_status(:ok)
    expect(checkout.order.reload.refunded_cents).to eq(1000)
    expect(checkout.payment.reload.refunds.succeeded.sum(:amount_cents)).to eq(1000)
    expect(checkout.order.reconciliation_exceptions).to be_empty
  end

  it "defers an empty charge refund list to operation events without quarantining an old aggregate" do
    checkout = create_pending_checkout(intent_id: "pi_unexplained_lower_total")
    post_stripe_event("payment_intent.succeeded", { id: "pi_unexplained_lower_total",
      amount_received: checkout.payment.amount_cents, currency: "usd" })
    allow(StripeService).to receive(:refund_payment).and_return(OpenStruct.new(id: "re_booked", status: "succeeded"))
    Commerce::RefundCreator.call(order: checkout.order, amount_cents: 1000, idempotency_key: "booked")

    post_stripe_event("charge.refunded", { id: "ch_unexplained", payment_intent: "pi_unexplained_lower_total",
      amount_refunded: 500, currency: "usd", refunds: { data: [] } })

    expect(response).to have_http_status(:ok)
    expect(checkout.order.reload.refunded_cents).to eq(1000)
    expect(checkout.order.reconciliation_exceptions).to be_empty
  end

  it "keeps an unexpanded aggregate discrepancy actionable until verified recovery" do
    checkout = create_pending_checkout(intent_id: "pi_no_embedded_refunds")
    post_stripe_event("payment_intent.succeeded", { id: "pi_no_embedded_refunds",
      amount_received: checkout.payment.amount_cents, currency: "usd" })
    allow(StripeService).to receive(:refund_payment).and_return(OpenStruct.new(id: "re_unexpanded", status: "pending"))
    refund = Commerce::RefundCreator.call(order: checkout.order, amount_cents: 1000, idempotency_key: "unexpanded")

    post_stripe_event("charge.refunded", { id: "ch_unexpanded", payment_intent: "pi_no_embedded_refunds",
      amount_refunded: 1000, currency: "usd" })
    expect(response).to have_http_status(:ok)
    expect(refund.reload).to be_pending
    expect(checkout.order.reload.refunded_cents).to eq(0)
    expect(checkout.order.reconciliation_exceptions.open).to exist(code: "refund_aggregate_requires_reconciliation")

    post_stripe_event("refund.updated", { id: "re_unexpanded", payment_intent: "pi_no_embedded_refunds",
      amount: 1000, currency: "usd", status: "succeeded" })
    expect(response).to have_http_status(:ok)
    expect(refund.reload).to be_succeeded
    expect(checkout.order.reload.refunded_cents).to eq(1000)
    expect(checkout.order.reconciliation_exceptions.open).to exist(code: "refund_aggregate_requires_reconciliation")
    issue = checkout.order.reconciliation_exceptions.open.find_by!(code: "refund_aggregate_requires_reconciliation")
    allow(StripeService).to receive(:list_refunds).and_return([OpenStruct.new(id: "re_unexpanded",
      payment_intent: "pi_no_embedded_refunds", amount: 1000, currency: "usd", status: "succeeded")])
    RefundReconciliationActions.call(type: "exception", id: issue.id, action: "resync", actor: create(:user, :admin))
    expect(issue.reload).to be_resolved
  end

  it "quarantines a lower charge snapshot whose listed operation does not match its booked amount" do
    checkout = create_pending_checkout(intent_id: "pi_mismatched_lower_total")
    post_stripe_event("payment_intent.succeeded", { id: "pi_mismatched_lower_total",
      amount_received: checkout.payment.amount_cents, currency: "usd" })
    allow(StripeService).to receive(:refund_payment).and_return(OpenStruct.new(id: "re_mismatch_booked", status: "succeeded"))
    Commerce::RefundCreator.call(order: checkout.order, amount_cents: 1000, idempotency_key: "mismatch-booked")

    post_stripe_event("charge.refunded", { id: "ch_mismatch", payment_intent: "pi_mismatched_lower_total",
      amount_refunded: 500, currency: "usd", refunds: { data: [
        { id: "re_mismatch_booked", amount: 500, currency: "usd", status: "succeeded" }
      ] } })

    expect(response).to have_http_status(:ok)
    expect(checkout.order.reload.refunded_cents).to eq(1000)
    expect(checkout.order.reconciliation_exceptions).to exist(code: "refund_operation_mismatch")
    expect(checkout.order.reconciliation_exceptions).to exist(code: "provider_refund_total_decreased")
    expect(AuditLog.find_by!(auditable: checkout.order.refunds.sole, action: "refund.unknown")).to have_attributes(
      source: "provider", outcome: "unknown", organization_id: event.organization_id, event_id: event.id)
  end
  it "keeps a declined intent and its holds retryable and fulfills its later success exactly once" do
    checkout = create_pending_checkout(intent_id: "pi_retry_decline")
    holds = checkout.order.inventory_holds.pluck(:id)
    post_stripe_event("payment_intent.payment_failed", { id: "pi_retry_decline", status: "requires_payment_method",
      last_payment_error: { code: "card_declined" } })
    expect(checkout.order.reload).to be_pending
    expect(checkout.payment.reload).to be_pending
    expect(checkout.order.inventory_holds.active.pluck(:id)).to eq(holds)
    post_stripe_event("payment_intent.succeeded", { id: "pi_retry_decline", amount_received: checkout.payment.amount_cents,
      currency: "usd", status: "succeeded" })
    expect(checkout.order.reload).to be_completed
    expect(checkout.order.tickets.count).to eq(1)
    post_stripe_event("payment_intent.payment_failed", { id: "pi_retry_decline", status: "requires_payment_method" })
    expect(checkout.order.reload).to be_completed
    expect(checkout.payment.reload).to be_succeeded
  end

  it "quarantines mismatched signed environment or connected account before fulfillment" do
    SiteSetting.instance.update!(payment_mode: "test")
    checkout = create_pending_checkout(intent_id: "pi_context")
    post "/webhooks/stripe", params: { id: "evt_wrong_context", type: "payment_intent.succeeded", livemode: true,
      account: "acct_wrong", data: { object: { id: "pi_context", amount_received: checkout.payment.amount_cents,
        currency: "usd" } } }.to_json, headers: { "Content-Type" => "application/json" }
    expect(response).to have_http_status(:ok)
    expect(checkout.order.reload).to be_pending
    expect(checkout.order.tickets).to be_empty
    expect(checkout.order.reconciliation_exceptions).to exist(code: "payment_context_mismatch")
  end
  it "labels provider processing and ignores an older decline snapshot" do
    checkout = create_pending_checkout(intent_id: "pi_processing")
    { "evt_processing" => ["payment_intent.processing", "processing", 200],
      "evt_stale_decline" => ["payment_intent.payment_failed", "requires_payment_method", 100] }.each do |id, (type, state, created)|
      post "/webhooks/stripe", params: { id: id, type: type, created: created,
        data: { object: { id: "pi_processing", status: state } } }.to_json,
        headers: { "Content-Type" => "application/json" }
    end
    expect(checkout.payment.reload.provider_payload["status"]).to eq("processing")
    expect(checkout.order.reload).to be_pending
    expect(OrderPresenter.call(checkout.order)).to include(payment_resumable: false)
  end
end

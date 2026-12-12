# frozen_string_literal: true

require "rails_helper"
require "ostruct"

RSpec.describe "Online box office card sales", type: :request do
  include ActiveJob::TestHelper
  include ActiveSupport::Testing::TimeHelpers

  let(:profile) { create(:organizer_profile) }
  let(:organization) { profile.organization }
  let(:event) { create(:event, :published, organizer_profile: profile, online_door_card_enabled: true, max_capacity: 20) }
  let(:ticket_type) { create(:ticket_type, event: event, price_cents: 1200) }
  let(:staff) { create(:user) }
  let(:path) { "/api/v1/organizer/events/#{event.id}/box_office_card_sales" }
  let(:headers) { auth_headers(staff).merge("X-Organization-Id" => organization.id.to_s, "Idempotency-Key" => "box-office-#{SecureRandom.uuid}") }
  let(:signing_fixture) { "local-door-webhook-signing-fixture" }
  let(:cart) { { payment_method: "door_card_link", line_items: [{ ticket_type_id: ticket_type.id, quantity: 1 }] } }

  before do
    create(:organization_membership, organization: organization, user: staff, role: :box_office)
    create(:event_staff_assignment, event: event, user: staff, role: :box_office)
    SiteSetting.instance.update_columns(payment_mode: "test")
    allow(StripeService).to receive(:payment_enabled?).and_return(true)
    allow(StripeService).to receive(:platform_account_id).with("test").and_return("acct_DoorFixture")
    allow(StripeService).to receive(:verify_payment_context!).and_return(true)
    allow(StripeCredentials).to receive(:webhook_secret).and_call_original
    allow(StripeCredentials).to receive(:webhook_secret).with("test").and_return(signing_fixture)
    allow(StripeService).to receive(:create_door_checkout_session) do |payment:, line_items:, expires_at:|
      expect(line_items.sum { |item| item[:quantity] * item.dig(:price_data, :unit_amount) }).to eq(payment.amount_cents)
      session_fixture(payment, expires_at)
    end
    allow(StripeService).to receive(:retrieve_door_checkout_session) do |payment|
      session_fixture(payment, payment.order.inventory_holds.first.expires_at)
    end
  end

  def session_fixture(payment, expires_at, status: "open")
    id = "cs_test_Door#{payment.id}"
    OpenStruct.new(id: id, status: status, payment_status: status == "complete" ? "paid" : "unpaid",
      amount_total: payment.amount_cents, currency: "usd",
      livemode: false, expires_at: expires_at.to_i, url: "https://checkout.stripe.com/c/pay/#{id}")
  end

  def create_sale(**overrides)
    post path, params: cart.merge(overrides), headers: headers
    expect(response).to have_http_status(:ok), response.body
    Order.find(response.parsed_body.fetch("id"))
  end

  def payment_intent(order, **overrides)
    payment = order.payments.sole
    { id: "pi_Door#{payment.id}", amount_received: payment.amount_cents, currency: "usd", status: "succeeded",
      metadata: { hafapass_door_payment: payment.id.to_s, hafapass_door_checkout: order.checkout_key_digest } }.merge(overrides)
  end

  def send_event(type, object, id: "evt_Door#{SecureRandom.hex(6)}", created_at: Time.current)
    payload = { id: id, type: type, livemode: false, created: created_at.to_i, data: { object: object } }.to_json
    timestamp = Time.current
    signature = Stripe::Webhook::Signature.compute_signature(timestamp, payload, signing_fixture)
    post "/webhooks/stripe", params: payload,
      headers: { "Content-Type" => "application/json", "Stripe-Signature" => "t=#{timestamp.to_i},v1=#{signature}" }
    expect(response).to have_http_status(:ok), response.body
  end

  it "defaults to off and rejects a new sale before reserving inventory" do
    expect(create(:event).online_door_card_enabled?).to be(false)
    event.update!(online_door_card_enabled: false)
    expect(StripeService).not_to receive(:create_door_checkout_session)
    expect { post path, params: cart, headers: headers }.not_to change(Order, :count)
    expect(response).to have_http_status(:unprocessable_content)
  end

  it "warns about a captured replacement checkout before the webhook without issuing tickets" do
    order = create_sale
    deadline = order.expires_at
    payment = order.payments.sole
    allow(StripeService).to receive(:retrieve_door_checkout_session).with(payment)
      .and_return(session_fixture(payment, deadline, status: "complete"))

    get "#{path}/#{order.id}", params: { check_provider: "1" }, headers: headers
    expect(response.parsed_body).to include("status" => "confirming", "checkout_url" => nil, "tickets" => [])

    travel_to(deadline + 5.seconds) do
      ExpireInventoryHoldsJob.perform_now
      get "#{path}/#{order.id}", params: { check_provider: "1" }, headers: headers
      expect(response.parsed_body).to include("status" => "confirming", "tickets" => [])
      retry_headers = headers.merge("Idempotency-Key" => "box-office-#{SecureRandom.uuid}")
      expect do
        post path, params: cart.merge(payment_method: "door_card_keyed"), headers: retry_headers
      end.not_to change(Order, :count)
      expect(response.parsed_body).to include("id" => order.id, "status" => "confirming", "tickets" => [])
      expect(order.reload).to be_expired
      expect(order.tickets).to be_empty

      send_event("payment_intent.succeeded", payment_intent(order))
      expect do
        post path, params: cart.merge(payment_method: "door_card_keyed"), headers: retry_headers
      end.not_to change(Order, :count)
      expect(response).to have_http_status(:conflict)
    end
    expect(order.reload).to be_completed
    expect(order.tickets.count).to eq(1)
    expect(StripeService).to have_received(:create_door_checkout_session).once
  end

  it "leaves a replacement uncreated when Stripe status is unavailable" do
    order = create_sale
    allow(StripeService).to receive(:retrieve_door_checkout_session).and_raise(Timeout::Error)

    expect do
      post path, params: cart, headers: headers.merge("Idempotency-Key" => "box-office-#{SecureRandom.uuid}")
    end.not_to change(Order, :count)
    expect(response).to have_http_status(:bad_gateway)
    expect(response.parsed_body).to include("order_id" => order.id, "reconciliation_required" => true)
  end

  it "blocks a second checkout while a complete Stripe Session still reports unpaid" do
    order = create_sale
    session = session_fixture(order.payments.sole, order.expires_at, status: "complete")
    session.payment_status = "unpaid"
    allow(StripeService).to receive(:retrieve_door_checkout_session).and_return(session)

    expect do
      post path, params: cart, headers: headers.merge("Idempotency-Key" => "box-office-#{SecureRandom.uuid}")
    end.not_to change(Order, :count)
    expect(response).to have_http_status(:bad_gateway)
    expect(response.parsed_body).to include("order_id" => order.id, "reconciliation_required" => true)
  end

  it "completes an on-time pass sale after its first night ends" do
    ended = create(:event, :completed, organizer_profile: profile)
    upcoming = create(:event, :published, organizer_profile: profile, starts_at: 1.hour.from_now)
    ticket_type.update!(is_pass: true, included_events: [ended, upcoming])

    order = create_sale
    expect do
      send_event("payment_intent.succeeded", payment_intent(order))
    end.not_to have_enqueued_job(LateCaptureRefundJob)
    expect(order.reload).to be_completed
    parent = order.tickets.find_by!(parent_ticket_id: nil)
    # Pass issuance keeps children for eligible completed nights as well.
    expect(order.tickets.where(parent_ticket_id: parent.id).pluck(:event_id)).to contain_exactly(ended.id, upcoming.id)
  end

  [false, true].each do |pass|
    it "refunds once after #{pass ? 'every night on the purchased pass' : 'the event'} ends" do
      start = Time.current
      if pass
        first_night = create(:event, :published, organizer_profile: profile, starts_at: start, ends_at: start + 10.minutes)
        last_night = create(:event, :published, organizer_profile: profile, starts_at: start + 15.minutes, ends_at: start + 25.minutes)
        ticket_type.update!(is_pass: true, included_events: [first_night, last_night])
        future_night = create(:event, :published, organizer_profile: profile)
        create(:ticket_type, event: event, is_pass: true, included_events: [future_night])
      else
        event.update!(starts_at: start, ends_at: start + 10.minutes, doors_open_at: start - 10.minutes)
      end
      order = create_sale
      travel_to(order.expires_at + 5.seconds) do
        expect(event.reload.effective_ends_at).to be > Time.current if pass
        ExpireInventoryHoldsJob.perform_now
        expect do
          2.times { send_event("payment_intent.succeeded", payment_intent(order)) }
        end.to have_enqueued_job(LateCaptureRefundJob).with(order.payments.sole.id).exactly(:once)
      end
      expect(order.reload).to be_expired
      expect(order.tickets).to be_empty
      expect(ReconciliationException.where(order: order).sole.details).to include("reason" => "admission_ended")
    end
  end

  it "throttles explicit Stripe status checks per signed-in user and order" do
    travel_to(Time.current.beginning_of_minute + 5.seconds) do
      order = create_sale
      path_to_order = "#{path}/#{order.id}"
      6.times do
        get path_to_order, params: { check_provider: "1" }, headers: headers
        expect(response).to have_http_status(:ok)
      end
      get "#{path}/0#{order.id}.json/", params: { check_provider: "1" }, headers: headers
      expect(response).to have_http_status(:too_many_requests)
      expect(response.headers["Retry-After"].to_i).to be_positive

      get path_to_order, headers: headers
      expect(response).to have_http_status(:ok)
      expect(StripeService).to have_received(:retrieve_door_checkout_session).with(order.payments.sole).exactly(6).times

      get path_to_order, params: { check_provider: "1" }, headers: auth_headers(profile.user)
      expect(response).to have_http_status(:ok)

      other_headers = headers.merge("Idempotency-Key" => "box-office-#{SecureRandom.uuid}")
      post path, params: cart.merge(line_items: [{ ticket_type_id: ticket_type.id, quantity: 2 }]), headers: other_headers
      expect(response).to have_http_status(:ok)
      get "#{path}/#{response.parsed_body.fetch('id')}", params: { check_provider: "1" }, headers: headers
      expect(response).to have_http_status(:ok)
    end
  end

  it "allows only an admin to change the event switch" do
    event.update!(online_door_card_enabled: false)
    patch "/api/v1/admin/events/#{event.id}", params: { online_door_card_enabled: true }, headers: headers
    expect(response).to have_http_status(:forbidden)
    expect(event.reload.online_door_card_enabled?).to be(false)
    patch "/api/v1/admin/events/#{event.id}", params: { online_door_card_enabled: true }, headers: auth_headers(create(:user, :admin))
    expect(response).to have_http_status(:ok)
    expect(event.reload.online_door_card_enabled?).to be(true)
  end

  it "runs Stripe online door card sales while the Clover door_card capability is disabled" do
    original_scope = ENV["HAFAPASS_LAUNCH_SCOPE"]
    original_caps = ENV["HAFAPASS_LAUNCH_CAPABILITIES"]
    ENV["HAFAPASS_LAUNCH_SCOPE"] = "general_admission"
    ENV.delete("HAFAPASS_LAUNCH_CAPABILITIES")

    expect(LaunchCapabilities.enabled?(:door_card)).to be(false)
    post "/api/v1/organizer/events/#{event.id}/box_office",
      params: cart.merge(payment_method: "door_card"),
      headers: headers
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body["code"]).to eq("launch_capability_disabled")

    order = create_sale
    expect(order.payment_method).to eq("door_card_link")
  ensure
    original_scope ? ENV["HAFAPASS_LAUNCH_SCOPE"] = original_scope : ENV.delete("HAFAPASS_LAUNCH_SCOPE")
    original_caps ? ENV["HAFAPASS_LAUNCH_CAPABILITIES"] = original_caps : ENV.delete("HAFAPASS_LAUNCH_CAPABILITIES")
  end

  it "rejects online door card sales on a live-money proof candidate even if the raw switch is forced true" do
    event.update_columns(live_money_proof_candidate: true, online_door_card_enabled: true)
    expect(StripeService).not_to receive(:create_door_checkout_session)
    expect { post path, params: cart, headers: headers }.not_to change(Order, :count)
    expect(response).to have_http_status(:unprocessable_content)
  end

  it "reserves the exact priced cart, shows the same session on retry, and hides tickets until paid" do
    expect(StripeService).not_to receive(:create_payment_intent)
    order = create_sale
    first = response.parsed_body
    expect(first).to include("status" => "waiting", "pending" => true, "tickets" => [])
    expect(order.service_fee_cents).to be_positive
    expect(order.expires_at).to be_within(2.seconds).of(35.minutes.from_now)
    expect(order.inventory_holds.sole).to have_attributes(expires_at: order.expires_at)
    expect(order.tickets).to be_empty
    expect(order.payments.sole).to have_attributes(provider: "stripe", provider_environment: "test")
    expect(order).to eq(create_sale)
    expect(response.parsed_body.fetch("checkout_url")).to eq(first.fetch("checkout_url"))
    expect(StripeService).to have_received(:create_door_checkout_session).once

    post path, params: cart.merge(payment_method: "door_card_keyed"), headers: headers
    expect(response).to have_http_status(:conflict)
    expect(Order.where(event: event).count).to eq(1)
  end

  it "retains the reservation and the exact Stripe request after a setup timeout" do
    attempts = []
    allow(StripeService).to receive(:create_door_checkout_session) do |payment:, line_items:, expires_at:|
      attempts << [payment.idempotency_key, line_items, expires_at]
      raise Timeout::Error if attempts.one?

      session_fixture(payment, expires_at)
    end
    post path, params: cart, headers: headers
    expect(response).to have_http_status(:bad_gateway)
    original_id = response.parsed_body.fetch("order_id")
    expect(Order.find(original_id).tickets).to be_empty
    expect(create_sale.id).to eq(original_id)
    expect(attempts).to eq([attempts.first, attempts.first])
  end

  it "checks Stripe after a lost setup response and records unpaid expiry only on positive evidence" do
    created_session = nil
    expect(StripeService).to receive(:create_door_checkout_session).once do |payment:, expires_at:, **|
      created_session = session_fixture(payment, expires_at)
      raise Timeout::Error
    end
    post path, params: cart, headers: headers
    expect(response).to have_http_status(:bad_gateway)
    order = Order.find(response.parsed_body.fetch("order_id"))
    deadline = order.expires_at
    payment = order.payments.sole
    expect(payment.stripe_checkout_session_id).to be_nil

    expect(StripeService).to receive(:find_door_checkout_session).with(payment).ordered.and_return(nil)
    get "#{path}/#{order.id}", params: { check_provider: "1" }, headers: headers
    expect(response).to have_http_status(:bad_gateway)
    expect(response.parsed_body).to include("reconciliation_required" => true, "order_id" => order.id)
    expect(payment.reload.stripe_checkout_session_id).to be_nil

    travel_to(deadline + 5.seconds) do
      expect { Commerce::OrderLifecycle.expire!(order) }.to have_enqueued_job(ExpireDoorCheckoutSessionJob).with(payment.id)
      created_session.status = "expired"
      expect(StripeService).to receive(:find_door_checkout_session).with(payment).ordered.and_return(created_session)
      get "#{path}/#{order.id}", params: { check_provider: "1" }, headers: headers
      expect(response.parsed_body).to include("payment_checked" => true, "status" => "expired", "terminal_state" => "failed")
      expect(payment.reload.stripe_checkout_session_id).to eq(created_session.id)
      expect(payment.stripe_checkout_url).to be_nil
      expect(order.tickets).to be_empty

      get "/api/v1/organizer/events/#{event.id}/box_office/recover", headers: headers
      expect(response.parsed_body).to include("state" => "failed")
      get "#{path}/#{order.id}", headers: headers
      expect(response.parsed_body).to include("payment_checked" => false, "terminal_state" => "failed")
    end
  end

  it "skips provider lookup when pending setup has not started" do
    allow_any_instance_of(Commerce::OnlineDoorSale).to receive(:open_session!)
    expect(StripeService).not_to receive(:find_door_checkout_session)

    order = create_sale
    get "#{path}/#{order.id}", params: { check_provider: "1" }, headers: headers
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to include("status" => "waiting", "payment_checked" => false, "can_retry_setup" => true)
  end

  it "records a never-created Session after the hold expires and the bounded lookup completes empty" do
    expect(StripeService).to receive(:create_door_checkout_session).once.and_raise(Timeout::Error)
    post path, params: cart, headers: headers
    order = Order.find(response.parsed_body.fetch("order_id"))
    payment = order.payments.sole
    expect(StripeService).to receive(:find_door_checkout_session).with(payment).and_return(nil)

    travel_to(order.expires_at + 5.seconds) do
      get "#{path}/#{order.id}", params: { check_provider: "1" }, headers: headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include("payment_checked" => true, "status" => "expired", "terminal_state" => "failed")
      expect(payment.reload.provider_payload).to include("door_checkout_session_status" => "never_created")
      expect(order.reload).to be_expired
      expect(order.tickets).to be_empty
    end
  end

  it "rechecks an empty Stripe lookup for a cancelled sale after the original hold expires" do
    expect(StripeService).to receive(:create_door_checkout_session).once.and_raise(Timeout::Error)
    post path, params: cart, headers: headers
    order = Order.find(response.parsed_body.fetch("order_id"))
    payment = order.payments.sole
    Commerce::OnlineDoorSale.cancel!(order)
    deadline = Commerce::OnlineDoorSale.setup_hold_deadline(order.reload)
    expect(StripeService).to receive(:find_door_checkout_session).with(payment).twice.and_return(nil)

    expect { ExpireDoorCheckoutSessionJob.perform_now(payment.id) }
      .to have_enqueued_job(ExpireDoorCheckoutSessionJob).with(payment.id).at(deadline)
    expect(Commerce::OnlineDoorSale.provider_closed?(order.reload)).to be(false)

    travel_to(deadline + 5.seconds) do
      ExpireDoorCheckoutSessionJob.perform_now(payment.id)
      expect(Commerce::OnlineDoorSale.provider_closed?(order.reload)).to be(true)
      expect(payment.reload.provider_payload).to include("door_checkout_session_status" => "never_created")
    end
  end

  it "checks the original Stripe Session on setup replay after the hold expires" do
    created_session = nil
    expect(StripeService).to receive(:create_door_checkout_session).once do |payment:, expires_at:, **|
      created_session = session_fixture(payment, expires_at, status: "complete")
      raise Timeout::Error
    end
    post path, params: cart, headers: headers
    order = Order.find(response.parsed_body.fetch("order_id"))
    payment = order.payments.sole
    expect(StripeService).to receive(:find_door_checkout_session).with(payment).and_return(created_session)

    travel_to(order.expires_at + 5.seconds) do
      Commerce::OrderLifecycle.expire!(order)
      expect { post path, params: cart, headers: headers }.not_to change(Order, :count)
      expect(response.parsed_body).to include("id" => order.id, "status" => "confirming",
        "checkout_url" => nil, "terminal_state" => nil, "tickets" => [])
      expect(payment.reload.stripe_checkout_session_id).to eq(created_session.id)

      send_event("payment_intent.succeeded", payment_intent(order))
      get "#{path}/#{order.id}", headers: headers
      expect(response.parsed_body).to include("status" => "paid", "terminal_state" => "completed")
    end
  end

  it "recovers and closes a lost Stripe Session in the expiry job" do
    expect(StripeService).to receive(:create_door_checkout_session).once.and_raise(Timeout::Error)
    post path, params: cart, headers: headers
    order = Order.find(response.parsed_body.fetch("order_id"))
    payment = order.payments.sole
    deadline = order.expires_at
    open_session = session_fixture(payment, deadline)
    expect(StripeService).to receive(:find_door_checkout_session).with(payment).and_return(open_session)
    expect(StripeService).to receive(:expire_door_checkout_session)
      .with(payment: payment, session_id: open_session.id).and_return(session_fixture(payment, deadline, status: "expired"))

    travel_to(deadline + 5.seconds) do
      Commerce::OrderLifecycle.expire!(order)
      ExpireDoorCheckoutSessionJob.perform_now(payment.id)
      expect(payment.reload.stripe_checkout_session_id).to eq(open_session.id)
      expect(Commerce::OnlineDoorSale.provider_closed?(order.reload)).to be(true)
    end
    closed_at = payment.provider_payload.fetch("door_checkout_session_closed_at")
    Commerce::OnlineDoorSale.record_session_closed!(payment, session_id: open_session.id)
    expect(payment.reload.provider_payload.fetch("door_checkout_session_closed_at")).to eq(closed_at)
  end

  it "scopes receipt, cancellation and email to the original seller with current event permission" do
    order = create_sale
    other_staff = create(:user)
    create(:organization_membership, organization: organization, user: other_staff, role: :box_office)
    create(:event_staff_assignment, event: event, user: other_staff, role: :box_office)
    other_headers = auth_headers(other_staff).merge("X-Organization-Id" => organization.id.to_s)
    get "#{path}/#{order.id}", headers: other_headers
    expect(response).to have_http_status(:not_found)
    delete "#{path}/#{order.id}", headers: other_headers
    expect(response).to have_http_status(:not_found)
    event.event_staff_assignments.where(user: staff).destroy_all
    get "#{path}/#{order.id}", headers: headers
    expect(response).to have_http_status(:forbidden)
    post "#{path}/#{order.id}/email", headers: headers
    expect(response).to have_http_status(:forbidden)
  end

  it "waits if Stripe completed while staff cancelled and fulfills only from the signed event" do
    order = create_sale(payment_method: "door_card_keyed")
    payment = order.payments.sole
    allow(StripeService).to receive(:expire_door_checkout_session).and_return(session_fixture(payment, order.expires_at, status: "complete"))
    delete "#{path}/#{order.id}", headers: headers
    expect(response.parsed_body).to include("status" => "waiting", "tickets" => [])
    expect { Commerce::PaymentRecovery.call(order: order) }.to raise_error(Commerce::PaymentRecovery::RecoveryError)

    expect do
      2.times { send_event("payment_intent.succeeded", payment_intent(order), id: "evt_DoorSuccess") }
      send_event("payment_intent.succeeded", payment_intent(order), id: "evt_DoorSuccessAgain")
    end.to change { order.tickets.count }.by(1)
    send_event("payment_intent.payment_failed", payment_intent(order, status: "requires_payment_method"))
    send_event("checkout.session.expired", { id: payment.reload.stripe_checkout_session_id, status: "expired" })

    expect(order.reload).to be_completed
    expect(payment.reload).to be_succeeded
    expect(payment.stripe_checkout_url).to be_nil
    expect(WebhookEvent.where(provider_event_id: "evt_DoorSuccess").count).to eq(1)
    get "#{path}/#{order.id}", headers: headers
    expect(response.parsed_body).to include("status" => "paid", "checkout_url" => nil, "pending" => false)
    expect(response.parsed_body.fetch("tickets").sole.fetch("scan_credential")).to eq(order.tickets.sole.scan_credential)
  end

  it "shows a retryable decline and queues one late refund after the released capacity sells", repayment_submitter: :active do
    ticket_type.update!(quantity_available: 1)
    order = create_sale
    payment = order.payments.sole
    send_event("payment_intent.payment_failed", payment_intent(order, status: "requires_payment_method"))
    get "#{path}/#{order.id}", headers: headers
    expect(response.parsed_body).to include("status" => "failed", "pending" => true, "tickets" => [])
    expect(order.inventory_holds.sole).to be_active

    send_event("checkout.session.expired", { id: payment.stripe_checkout_session_id, status: "expired" })
    expect(order.reload).to be_expired
    expect(order.inventory_holds.current).to be_empty
    expect(payment.reload.stripe_checkout_url).to be_nil
    post "/api/v1/organizer/events/#{event.id}/box_office", params: cart.merge(payment_method: "door_cash"),
      headers: headers.merge("Idempotency-Key" => "box-office-#{SecureRandom.uuid}")
    expect(response).to have_http_status(:created)
    replacement = Order.find(response.parsed_body.fetch("id"))
    expect do
      2.times { send_event("payment_intent.succeeded", payment_intent(order)) }
    end.to have_enqueued_job(LateCaptureRefundJob).with(payment.id).exactly(:once)
    expect(order.tickets).to be_empty
    expect(replacement.tickets.count).to eq(1)
    expect(ticket_type.reload.quantity_sold).to eq(1)
    expect(ReconciliationException.where(payment: payment, code: Commerce::LateCaptureRefund::CODES).count).to eq(1)
    expect(StripeService).to receive(:refund_payment).once.with("pi_Door#{payment.id}",
      amount_cents: payment.amount_cents, reason: "late_capture_refund",
      idempotency_key: "late-capture:payment:#{payment.id}:op:1", payment: payment)
      .and_return(OpenStruct.new(id: "re_DoorCapacity", status: "succeeded", amount: payment.amount_cents, currency: "usd",
        payment_intent: "pi_Door#{payment.id}"))
    2.times { LateCaptureRefundJob.perform_now(payment.id) }
    expect(payment.reload).to be_refunded
    expect(order.refunds.sole).to be_succeeded
  end

  it "classifies a door capture after its released capacity sold, once, from the signed event (A1 tranche 2)" do
    ticket_type.update!(quantity_available: 1)
    order = create_sale
    payment = order.payments.sole
    send_event("checkout.session.expired", { id: payment.stripe_checkout_session_id, status: "expired" })
    expect(order.reload).to be_expired
    post "/api/v1/organizer/events/#{event.id}/box_office", params: cart.merge(payment_method: "door_cash"),
      headers: headers.merge("Idempotency-Key" => "box-office-#{SecureRandom.uuid}")
    expect(response).to have_http_status(:created)

    expect do
      send_event("payment_intent.succeeded", payment_intent(order), id: "evt_DoorLateClassified")
      send_event("payment_intent.succeeded", payment_intent(order), id: "evt_DoorLateClassified")
      send_event("payment_intent.succeeded", payment_intent(order), id: "evt_DoorLateClassifiedAgain")
    end.to have_enqueued_job(LateCaptureRefundJob).with(payment.id).exactly(:once)

    capture = UnfulfilledCapture.find_by!(payment: payment)
    receipt = WebhookEvent.find_by!(provider_event_id: "evt_DoorLateClassified")
    expect(capture).to have_attributes(order_id: order.id, capture_scope: "order",
      code: "late_payment_success_after_hold_expiry", captured_cents: payment.amount_cents, provenance: "lifecycle")
    expect(capture.capture_recorded_at).to eq(payment.reload.capture_recorded_at)
    expect(capture.proceeds_cents + capture.fee_cents + capture.organizer_fee_cents + capture.tax_cents).to eq(order.total_cents)
    expect(capture.provenance_evidence).to include("source" => "signed_webhook", "webhook_event_id" => receipt.id,
      "provider_object_id" => "pi_Door#{payment.id}", "amount_cents" => payment.amount_cents)
    expect(order.reload.never_fulfilled_at).to eq(capture.created_at)
    expect(order).to be_expired
    expect(order.tickets).to be_empty
    expect(UnfulfilledCapture.count).to eq(1)
    expect(ReconciliationException.where(payment: payment, code: Commerce::LateCaptureRefund::CODES).count).to eq(1)
    expect(ticket_type.reload.quantity_sold).to eq(1)
  end

  it "keeps the legacy reopen guard and never reopens a classified door payment" do
    order = create_sale
    payment = order.payments.sole
    send_event("checkout.session.expired", { id: payment.stripe_checkout_session_id, status: "expired" })
    event.update!(status: :cancelled)
    send_event("payment_intent.succeeded", payment_intent(order))
    expect(UnfulfilledCapture.find_by!(payment: payment)).to be_present
    event.update!(status: :published)

    # Capacity is free again, but the classified payment stays unfulfilled.
    send_event("payment_intent.succeeded", payment_intent(order), id: "evt_DoorAfterClassified")
    expect(order.reload).to be_expired
    expect(order.tickets).to be_empty
    expect(order.never_fulfilled_at).to be_present
  end

  it "releases a Session that expired before its create response was saved" do
    order = create_sale
    payment = order.payments.sole
    session_id = payment.stripe_checkout_session_id
    payment.update!(stripe_checkout_session_id: nil, stripe_checkout_url: nil)
    send_event("checkout.session.expired", { id: session_id, status: "expired",
      metadata: payment_intent(order).fetch(:metadata) })
    expect(order.reload).to be_expired
    expect(order.inventory_holds.current).to be_empty
    expect(payment.reload.stripe_checkout_session_id).to eq(session_id)
  end

  it "refunds rather than issues if the event was cancelled before confirmation" do
    order = create_sale
    event.update!(status: :cancelled)
    expect do
      send_event("payment_intent.succeeded", payment_intent(order))
    end.to have_enqueued_job(LateCaptureRefundJob).with(order.payments.sole.id)
    expect(order.tickets).to be_empty
    expect(order.reload).to be_expired
  end

  [false, true].each do |sweep_first|
    it "issues tickets on delayed confirmation #{sweep_first ? 'after' : 'before'} the expiry sweep if capacity is free" do
      order = create_sale
      deadline = order.expires_at
      travel_to(deadline + 5.seconds) do
        expect(order.inventory_holds.current).to be_empty
        if sweep_first
          expect do
            ExpireInventoryHoldsJob.perform_now
          end.to have_enqueued_job(ExpireDoorCheckoutSessionJob).with(order.payments.sole.id)
          expect(order.reload).to be_expired
        end
        expect do
          2.times { send_event("payment_intent.succeeded", payment_intent(order), created_at: deadline - 2.seconds) }
        end.not_to have_enqueued_job(LateCaptureRefundJob)
      end
      expect(order.reload).to be_completed
      expect(order.tickets.count).to eq(1)
      expect(order.inventory_holds.sole).to be_consumed
      expect(order.inventory_holds.sole).to have_attributes(released_at: nil, release_reason: nil)
      expect(ticket_type.reload.quantity_sold).to eq(1)
    end
  end

  it "closes Stripe after non-staff local cancellation" do
    order = create_sale
    payment = order.payments.sole
    expect do
      Commerce::OrderLifecycle.cancel!(order)
    end.to have_enqueued_job(ExpireDoorCheckoutSessionJob).with(payment.id)
    expect(StripeService).to receive(:expire_door_checkout_session)
      .with(payment: payment, session_id: payment.stripe_checkout_session_id)
      .and_return(session_fixture(payment, order.inventory_holds.sole.expires_at, status: "expired"))
    ExpireDoorCheckoutSessionJob.perform_now(payment.id)
  end

  it "keeps a saved reservation accessible without opening Stripe after the switch is disabled" do
    allow(StripeService).to receive(:create_door_checkout_session).and_raise(Timeout::Error)
    post path, params: cart, headers: headers
    expect(response).to have_http_status(:bad_gateway)
    order_id = response.parsed_body.fetch("order_id")
    event.update!(online_door_card_enabled: false)

    post path, params: cart, headers: headers
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to include("id" => order_id, "checkout_url" => nil, "can_retry_setup" => false)
    expect(StripeService).to have_received(:create_door_checkout_session).once
  end

  it "rejects a stale all-in quote before reserving or opening Stripe" do
    expect(StripeService).not_to receive(:create_door_checkout_session)
    expect do
      post path, params: cart.merge(expected_total_cents: 1), headers: headers
    end.not_to change(Order, :count)
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body).to include("code" => "price_changed", "reconciliation_required" => false)
  end

  it "lists the seller's pending and recently paid receipts and lets an assigned manager recover or email them" do
    paid = create_sale(buyer_email: "buyer@example.test")
    send_event("payment_intent.succeeded", payment_intent(paid))
    post path, params: cart, headers: headers.merge("Idempotency-Key" => "box-office-#{SecureRandom.uuid}")
    pending = Order.find(response.parsed_body.fetch("id"))
    manager = create(:user)
    create(:organization_membership, organization: organization, user: manager, role: :box_office)
    assignment = create(:event_staff_assignment, event: event, user: manager, role: :manager)
    manager_headers = auth_headers(manager).merge("X-Organization-Id" => organization.id.to_s)
    [headers, manager_headers, auth_headers(profile.user).merge("X-Organization-Id" => organization.id.to_s)].each do |actor_headers|
      get path, headers: actor_headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("orders").pluck("id", "status")).to eq([[pending.id, "waiting"], [paid.id, "paid"]])
      expect(response.parsed_body.fetch("orders").first).not_to have_key("checkout_url")
    end
    get "#{path}/#{paid.id}", headers: manager_headers
    expect(response.parsed_body.fetch("tickets").size).to eq(1)
    post "#{path}/#{paid.id}/email", headers: manager_headers
    expect(response).to have_http_status(:accepted)
    expect(response.parsed_body).to include("ticket_email_status" => "queued")

    assignment.update!(role: :box_office)
    get path, headers: manager_headers
    expect(response.parsed_body.fetch("orders")).to be_empty
    get "#{path}/#{paid.id}", headers: manager_headers
    expect(response).to have_http_status(:not_found)
    delete "#{path}/#{pending.id}", headers: manager_headers
    expect(response).to have_http_status(:not_found)
  end

  it "records a mismatch without issuing tickets or overwriting the payment intent identity" do
    order = create_sale
    send_event("payment_intent.succeeded", payment_intent(order, amount_received: 1))
    expect(order.reload).to be_pending
    expect(order.tickets).to be_empty
    expect(order.payments.sole.provider_payment_id).to be_nil
    expect(ReconciliationException).to exist(order: order, code: "payment_context_mismatch")
  end

  it "cancels only after Stripe confirms expiry and clears the payment link" do
    order = create_sale
    payment = order.payments.sole
    allow(StripeService).to receive(:expire_door_checkout_session).and_raise(Stripe::APIConnectionError.new("fixture"))
    delete "#{path}/#{order.id}", headers: headers
    expect(response).to have_http_status(:bad_gateway)
    expect(order.reload).to be_pending
    expect(order.inventory_holds.current).to exist

    expect(StripeService).to receive(:expire_door_checkout_session).with(payment: payment, session_id: payment.stripe_checkout_session_id)
      .and_return(session_fixture(payment, order.expires_at, status: "expired"))
    delete "#{path}/#{order.id}", headers: headers
    expect(response.parsed_body).to include("status" => "cancelled", "pending" => false, "checkout_url" => nil)
    expect(order.inventory_holds.current).to be_empty
    expect(payment.reload.stripe_checkout_url).to be_nil
  end

  it "queues a requested phone link only once through simulated transactional delivery" do
    order = create_sale(buyer_email: "buyer@example.test")
    expect(Resend::Emails).not_to receive(:send)
    expect do
      2.times { post "#{path}/#{order.id}/email", headers: headers }
    end.to change { order.message_deliveries.where(template: "door_payment_link").count }.by(1)
    expect(response).to have_http_status(:accepted)
    delivery = order.message_deliveries.where(template: "door_payment_link").sole
    expect(delivery).to have_attributes(provider: "simulated", recipient: "buyer@example.test")
    MessageDeliveryJob.perform_now(delivery.id)
    expect(delivery.reload).to be_sent
  end

  it "reports the two hosted methods separately and includes their proceeds in the Stripe-paid settlement" do
    phone = create_sale
    send_event("payment_intent.succeeded", payment_intent(phone))
    post path, params: cart.merge(payment_method: "door_card_keyed"),
      headers: headers.merge("Idempotency-Key" => "box-office-#{SecureRandom.uuid}")
    expect(response).to have_http_status(:ok)
    keyed = Order.find(response.parsed_body.fetch("id"))
    send_event("payment_intent.succeeded", payment_intent(keyed))
    [
      ["door_cash", 2500],
      ["door_card", 1300]
    ].each do |method, cents|
      create(:order, :completed, event: event, total_cents: cents, subtotal_cents: cents,
        service_fee_cents: 0, source: "box_office", payment_method: method)
    end

    get "/api/v1/organizer/events/#{event.id}/box_office/summary", headers: headers
    expect(response.parsed_body.fetch("by_payment_method")).to eq(
      "door_cash" => 2500, "door_card" => 1300, "door_card_link" => phone.total_cents, "door_card_keyed" => keyed.total_cents
    )
    channels = EventSalesAnalytics.call(event).fetch(:sales_by_channel).index_by { |row| row[:channel] }
    expect(channels.fetch("door_card_link")[:orders]).to eq(1)
    expect(channels.fetch("door_card_keyed")[:orders]).to eq(1)
    expect(FinanceExports.each_order_row([event]).map { |row| row[:payment_method] }).to contain_exactly(
      "door_cash", "door_card", "door_card_link", "door_card_keyed"
    )
    lines = Settlements::Calculator.new(event).call.items
    hosted_lines = lines.select { |line| line[:metadata][:payment_method].in?(Order::ONLINE_DOOR_CARD_METHODS) }
    expect(hosted_lines.pluck(:kind)).to eq(["sale_proceeds", "sale_proceeds"])
    expect(hosted_lines.sum { |line| line[:amount_cents] }).to eq(2400)
    expect(phone.payments.sole.provider).to eq("stripe")
  end

  it "resumes an existing online door-card checkout on retry even after its sales location is removed" do
    event.update!(box_office_locations: [{ "name" => "Door", "admits_at_door" => true }, { "name" => "Deal Depot", "admits_at_door" => false }])
    retry_headers = headers
    order = create_sale(sales_location: "Deal Depot")
    expect(order.sales_location).to eq("Deal Depot")

    # Manager removes Deal Depot after the create response was lost
    event.update!(box_office_locations: [{ "name" => "Door", "admits_at_door" => true }])

    expect do
      post path, params: cart.merge(sales_location: "Deal Depot"), headers: retry_headers
    end.not_to change(Order, :count)
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body).to include("id" => order.id, "sales_location" => "Deal Depot", "status" => "waiting")

    # A brand-new key for the removed location is still rejected as a terminal failure
    fresh_headers = headers.merge("Idempotency-Key" => "box-office-#{SecureRandom.uuid}")
    expect do
      post path, params: cart.merge(sales_location: "Deal Depot"), headers: fresh_headers
    end.not_to change(Order, :count)
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body).to include("reconciliation_required" => false, "terminal_state" => "failed")
  end

  it "reports outcome_unknown on recovery after local hold expiry until Stripe confirms session closure" do
    other_seller = create(:user)
    create(:organization_membership, organization: organization, user: other_seller, role: :box_office)
    create(:event_staff_assignment, event: event, user: other_seller, role: :box_office)
    other_headers = auth_headers(other_seller).merge("X-Organization-Id" => organization.id.to_s)

    sale_headers = headers
    sale_key = sale_headers.fetch("Idempotency-Key")
    order = create_sale
    payment = order.payments.sole
    deadline = order.expires_at

    # Local hold expiry commits before ExpireDoorCheckoutSessionJob runs or webhook arrives
    travel_to(deadline + 5.seconds) do
      expect(Commerce::OrderLifecycle.expire!(order)).to be(true)
      expect(order.reload).to be_expired

      # Both original seller and second seller without card access MUST see outcome_unknown, never failed
      get "/api/v1/organizer/events/#{event.id}/box_office/recover",
        headers: other_headers.merge("Idempotency-Key" => sale_key)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include(
        "found" => true,
        "state" => "outcome_unknown",
        "order_id" => order.id,
        "card_sale_accessible" => false,
        "receipt" => nil
      )

      get "/api/v1/organizer/events/#{event.id}/box_office/recover",
        headers: sale_headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include(
        "found" => true,
        "state" => "outcome_unknown",
        "card_sale_accessible" => true
      )

      # If Stripe says the session actually completed, closure is NOT recorded and recovery stays outcome_unknown
      allow(StripeService).to receive(:expire_door_checkout_session).with(payment: payment, session_id: payment.stripe_checkout_session_id)
        .and_return(session_fixture(payment, deadline, status: "complete"))
      ExpireDoorCheckoutSessionJob.perform_now(payment.id)
      get "/api/v1/organizer/events/#{event.id}/box_office/recover",
        headers: other_headers.merge("Idempotency-Key" => sale_key)
      expect(response.parsed_body.fetch("state")).to eq("outcome_unknown")

      # Once Stripe confirms the checkout session is expired, recovery reports failed
      allow(StripeService).to receive(:expire_door_checkout_session).with(payment: payment, session_id: payment.stripe_checkout_session_id)
        .and_return(session_fixture(payment, deadline, status: "expired"))
      ExpireDoorCheckoutSessionJob.perform_now(payment.id)
      get "/api/v1/organizer/events/#{event.id}/box_office/recover",
        headers: other_headers.merge("Idempotency-Key" => sale_key)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include("found" => true, "state" => "failed", "receipt" => nil)
    end
  end

  context "with an age-restricted ticket type (stored door_check_mode: instant)" do
    let(:event) do
      create(:event, :published, organizer_profile: profile,
        online_door_card_enabled: true, max_capacity: 20,
        age_restriction: :eighteen_plus, starts_at: 1.hour.ago, ends_at: 5.hours.from_now)
    end
    let(:ticket_type) { create(:ticket_type, event: event, price_cents: 1200, door_check_mode: "instant") }

    %w[door_card_link door_card_keyed].each do |pm|
      it "ignores stale admit_now for #{pm}, returns age_alerts before payment and scan_now once paid" do
        restricted_cart = { payment_method: pm, line_items: [{ ticket_type_id: ticket_type.id, quantity: 1 }], admit_now: true }
        post path, params: restricted_cart, headers: headers
        expect(response).to have_http_status(:ok), response.body
        order = Order.find(response.parsed_body.fetch("id"))

        pending_body = response.parsed_body
        expect(pending_body).to include("status" => "waiting")
        expect(pending_body.fetch("age_alerts")).to include(a_string_matching(/CHECK ID.*18/))
        expect(pending_body).not_to have_key("scan_now")
        expect(order.tickets).to be_empty

        send_event("payment_intent.succeeded", payment_intent(order))
        expect(order.reload).to be_completed
        expect(order.tickets.none?(&:checked_in?)).to be true
        expect(AdmissionAction.where(ticket: order.tickets).count).to eq(0)

        get "#{path}/#{order.id}", headers: headers
        paid_body = response.parsed_body
        expect(paid_body).to include("status" => "paid")
        expect(paid_body.fetch("age_alerts")).to include(a_string_matching(/CHECK ID.*18/))
        scan_now = paid_body.fetch("scan_now")
        expect(scan_now).to include("message" => "Scan now · check ID")
        expect(scan_now.fetch("restricted_types")).to include(
          hash_including("ticket_type_id" => ticket_type.id, "admission_event_id" => event.id)
        )
      end
    end
  end

  it "records provider closure from checkout.session.expired webhook even after local expiry" do
    sale_headers = headers
    sale_key = sale_headers.fetch("Idempotency-Key")
    order = create_sale
    payment = order.payments.sole
    deadline = order.expires_at

    travel_to(deadline + 5.seconds) do
      Commerce::OrderLifecycle.expire!(order)
      get "/api/v1/organizer/events/#{event.id}/box_office/recover", headers: sale_headers
      expect(response.parsed_body.fetch("state")).to eq("outcome_unknown")

      send_event("checkout.session.expired", {
        id: payment.stripe_checkout_session_id,
        status: "expired",
        metadata: { hafapass_door_payment: payment.id.to_s, hafapass_door_checkout: order.checkout_key_digest }
      })

      get "/api/v1/organizer/events/#{event.id}/box_office/recover", headers: sale_headers
      expect(response.parsed_body.fetch("state")).to eq("failed")
    end
  end
end

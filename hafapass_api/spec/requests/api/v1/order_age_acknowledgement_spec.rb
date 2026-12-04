# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Order age acknowledgement compatibility (p1.01)", type: :request do
  # The outgoing bundle's requests were fingerprinted with these fields on 25fb3b6b.
  let(:legacy_checkout_digest_fields) do
    %w[
      event_id buyer_email buyer_name buyer_phone line_items promo_code_id promo_code catalog_items
      registration_answers waiver_acceptances referral_code attribution waitlist_offer_token seat_hold_token
      terms_accepted terms_version live_money_proof marketing_opt_in expected_total_cents attendee_assignments waiting_room_token
    ]
  end

  let(:event) { create(:event, :published, age_restriction: :eighteen_plus, timezone: "Pacific/Guam") }
  let!(:ticket_type) { create(:ticket_type, event: event, price_cents: 2_500) }
  let(:buyer_terms_version) { PolicyRegistry.buyer_terms[:version] }
  let(:checkout_key) { "f" * 64 }

  def pre_release_digest(payload, user_id: nil)
    canonical = payload.deep_stringify_keys.slice(*legacy_checkout_digest_fields)
    canonical["authenticated_buyer_id"] = user_id
    CheckoutAttempt.fingerprint(canonical)
  end

  def base_checkout_payload(extra = {})
    {
      event_id: event.id,
      checkout_key: checkout_key,
      buyer_email: "buyer@example.invalid",
      buyer_name: "Jane Buyer",
      line_items: [{ ticket_type_id: ticket_type.id, quantity: 1 }],
      terms_accepted: true,
      terms_version: buyer_terms_version
    }.merge(extra)
  end

  before do
    allow(EmailService).to receive(:send_order_confirmation_async)
    SiteSetting.instance.update!(payment_mode: "test")
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("STRIPE_TEST_SECRET_KEY").and_return("sk_test_age_compat")
    allow(ENV).to receive(:[]).with("STRIPE_TEST_PLATFORM_ACCOUNT_ID").and_return("acct_testplatform")
    allow(ENV).to receive(:[]).with("STRIPE_TEST_PUBLISHABLE_KEY").and_return("pk_test_age_compat")
    allow(StripeService).to receive(:create_payment_intent).and_return(
      OpenStruct.new(id: "pi_test_age_compat", client_secret: "pi_test_age_compat_secret",
        allowed_payment_method_types: ["card"], payment_method_types: ["card"])
    )
    intents = double("payment intent API")
    client = instance_double(Stripe::StripeClient, v1: double("v1", payment_intents: intents,
      accounts: double("accounts", retrieve_current: OpenStruct.new(id: "acct_testplatform"))))
    allow(Stripe::StripeClient).to receive(:new).with("sk_test_age_compat").and_return(client)
    allow(intents).to receive(:retrieve) do |pi_id, **_kwargs|
      payment = Payment.find_by!(provider_payment_id: pi_id)
      OpenStruct.new(id: pi_id, client_secret: "pi_test_age_compat_secret", amount: payment.amount_cents,
        currency: payment.currency, livemode: false, status: "requires_payment_method", amount_received: 0,
        allowed_payment_method_types: ["card"], payment_method_types: ["card"])
    end
  end

  it "keeps exact prior SHA-256 fingerprints for outgoing direct requests, records not_collected while enforcement is off, and replays across a rule change" do
    payload = base_checkout_payload
    expected_old_digest = pre_release_digest(payload)

    post "/api/v1/orders", params: payload, as: :json
    expect(response).to have_http_status(:created)

    order = Order.find(response.parsed_body.fetch("id"))
    expect(order.checkout_request_digest).to eq(expected_old_digest)
    expect(order.age_acknowledgement_status).to eq("not_collected")
    expect(order.age_acknowledged_at).to be_nil
    expect(order.age_acknowledgement_scope).to eq([
      {
        "selling_ticket_type_id" => ticket_type.id,
        "admission_event_id" => event.id,
        "min_age" => 18,
        "rule_version" => 1,
        "disclosure_version" => "age-photo-id-v1",
        "timezone" => "Pacific/Guam",
        "no_refund_disclosed" => false
      }
    ])

    # Tighten the event rule via the locked organizer writer and enable enforcement.
    organizer = event.organization.organization_memberships.first&.user || create(:user).tap do |u|
      create(:organization_membership, organization: event.organization, user: u, role: :owner)
    end
    patch "/api/v1/organizer/events/#{event.id}",
      params: { age_restriction: "twenty_one_plus" },
      headers: auth_headers(organizer),
      as: :json
    expect(response).to have_http_status(:ok)
    expect(event.reload.age_rule_version).to eq(2)
    expect(event.age_restriction).to eq("twenty_one_plus")

    # Replay the exact outgoing request with enforcement ON: resumes stored order without failing.
    with_env("HAFAPASS_ENFORCE_AGE_ACKNOWLEDGEMENT" => "true") do
      post "/api/v1/orders", params: payload, as: :json
      expect(response).to have_http_status(:created)
      expect(response.parsed_body.fetch("id")).to eq(order.id)
      expect(order.reload.age_acknowledgement_status).to eq("not_collected")
      expect(order.age_acknowledgement_scope.first["min_age"]).to eq(18)

      # Inactive optional age field also hashes identically and replays the same order.
      post "/api/v1/orders", params: payload.merge(age_acknowledgement: { confirmed: false }), as: :json
      expect(response).to have_http_status(:created)
      expect(response.parsed_body.fetch("id")).to eq(order.id)

      # Payment recovery also continues working unchanged across the rule change.
      guest_token = response.parsed_body.fetch("guest_access_token")
      post "/api/v1/orders/#{order.id}/payment_resume",
        headers: { "X-Guest-Order-Token" => guest_token },
        as: :json
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("id")).to eq(order.id)
    end
  end

  it "keeps exact prior fingerprints for outgoing waiting-room requests and replays across a rule change" do
    admin = create(:user, :admin)
    patch "/api/v1/admin/events/#{event.id}/waiting_room",
      params: { enabled: true, admissions_per_second: 5 },
      headers: auth_headers(admin),
      as: :json
    expect(response).to have_http_status(:ok)

    post "/api/v1/events/#{event.slug}/waiting_room",
      headers: { "X-Waiting-Room-Id" => "1".rjust(64, "0") }
    expect(response).to have_http_status(:ok)
    raw_token = response.parsed_body.fetch("admission_token")

    payload = base_checkout_payload(waiting_room_token: raw_token)
    expected_old_digest = pre_release_digest(payload)

    post "/api/v1/orders", params: payload, as: :json
    expect(response).to have_http_status(:created)

    order = Order.find(response.parsed_body.fetch("id"))
    expect(order.checkout_request_digest).to eq(expected_old_digest)
    expect(order.age_acknowledgement_status).to eq("not_collected")

    event.update!(age_restriction: :twenty_one_plus)
    expect(event.age_rule_version).to eq(2)

    with_env("HAFAPASS_ENFORCE_AGE_ACKNOWLEDGEMENT" => "true") do
      post "/api/v1/orders", params: payload, as: :json
      expect(response).to have_http_status(:created)
      expect(response.parsed_body.fetch("id")).to eq(order.id)
    end
  end

  it "records acknowledged status, timestamp, and canonical digest for active matching scope, and rejects stale active scope even while enforcement is off" do
    valid_ack = {
      confirmed: true,
      scope: [
        {
          selling_ticket_type_id: ticket_type.id,
          admission_event_id: event.id,
          min_age: 18,
          rule_version: 1,
          disclosure_version: "age-photo-id-v1"
        }
      ]
    }
    payload = base_checkout_payload(age_acknowledgement: valid_ack)
    old_digest = pre_release_digest(base_checkout_payload)

    post "/api/v1/orders", params: payload, as: :json
    expect(response).to have_http_status(:created)

    order = Order.find(response.parsed_body.fetch("id"))
    expect(order.checkout_request_digest).not_to eq(old_digest)
    expect(order.age_acknowledgement_status).to eq("acknowledged")
    expect(order.age_acknowledged_at).to be_present
    expect(order.age_acknowledgement_scope.first).to include(
      "min_age" => 18,
      "rule_version" => 1,
      "disclosure_version" => "age-photo-id-v1",
      "no_refund_disclosed" => false
    )

    # Same checkout key with a different active acknowledgement conflicts.
    drifted_ack = valid_ack.merge(scope: [valid_ack[:scope].first.merge(min_age: 21)])
    post "/api/v1/orders", params: base_checkout_payload(age_acknowledgement: drifted_ack), as: :json
    expect(response).to have_http_status(:unprocessable_entity)

    # Tighten the event to 21+ (rule_version becomes 2).
    event.update!(age_restriction: :twenty_one_plus)
    expect(event.age_rule_version).to eq(2)

    # Stale checked submission on a NEW checkout key gets 422 refresh error EVEN WITH ENFORCEMENT OFF,
    # before any order, inventory hold, or payment is written.
    stale_key = "e" * 64
    expect {
      post "/api/v1/orders", params: base_checkout_payload(checkout_key: stale_key, age_acknowledgement: valid_ack), as: :json
    }.not_to change { [Order.count, InventoryHold.count, Payment.count] }

    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["code"]).to eq("age_confirmation_refresh_required")
    expect(response.parsed_body["error"]).to eq("Please refresh to confirm age")
  end

  it "requires a refresh for a previously checked rule after the event becomes all ages" do
    previous_acknowledgement = {
      confirmed: true,
      scope: [
        {
          selling_ticket_type_id: ticket_type.id,
          admission_event_id: event.id,
          min_age: 18,
          rule_version: 1,
          disclosure_version: "age-photo-id-v1"
        }
      ]
    }
    event.update!(age_restriction: :all_ages)

    expect {
      post "/api/v1/orders",
        params: base_checkout_payload(age_acknowledgement: previous_acknowledgement),
        as: :json
    }.not_to change { [Order.count, InventoryHold.count, Payment.count] }
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["code"]).to eq("age_confirmation_refresh_required")

    with_env("HAFAPASS_ENFORCE_AGE_ACKNOWLEDGEMENT" => "true") do
      post "/api/v1/orders", params: base_checkout_payload(checkout_key: "e" * 64), as: :json
      expect(response).to have_http_status(:created)
      expect(Order.find(response.parsed_body.fetch("id")).age_acknowledgement_status).to be_nil
    end
  end

  it "rejects missing evidence with 422 refresh error when enforcement is enabled" do
    with_env("HAFAPASS_ENFORCE_AGE_ACKNOWLEDGEMENT" => "true") do
      expect {
        post "/api/v1/orders", params: base_checkout_payload, as: :json
      }.not_to change { [Order.count, InventoryHold.count, Payment.count] }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("age_confirmation_refresh_required")
      expect(response.parsed_body["error"]).to eq("Please refresh to confirm age")
    end
  end

  it "requires a refresh after the last ticket is removed from a cart with extras" do
    item = create(:catalog_item, event: event, price_cents: 500, active: true)
    catalog_payload = base_checkout_payload(
      line_items: [],
      catalog_items: [{ catalog_item_id: item.id, quantity: 1 }]
    )
    previous_acknowledgement = {
      confirmed: true,
      scope: [{
        selling_ticket_type_id: ticket_type.id,
        admission_event_id: event.id,
        min_age: 18,
        rule_version: 1,
        disclosure_version: "age-photo-id-v1"
      }]
    }

    expect {
      post "/api/v1/orders",
        params: catalog_payload.merge(age_acknowledgement: previous_acknowledgement),
        as: :json
    }.not_to change { [Order.count, InventoryHold.count, CatalogItemHold.count, Payment.count] }
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body).to include(
      "code" => "age_confirmation_refresh_required",
      "error" => "Please refresh to confirm age"
    )

    with_env("HAFAPASS_ENFORCE_AGE_ACKNOWLEDGEMENT" => "true") do
      post "/api/v1/orders", params: catalog_payload.merge(checkout_key: "e" * 64), as: :json
      expect(response).to have_http_status(:created)
      order = Order.find(response.parsed_body.fetch("id"))
      expect(order.age_acknowledgement_status).to be_nil
      expect(order.age_acknowledgement_scope).to eq([])
    end
  end

  it "rejects conflicting duplicate scope pairs before claiming a checkout attempt" do
    conflicting_ack = {
      confirmed: true,
      scope: [
        { selling_ticket_type_id: ticket_type.id, admission_event_id: event.id, min_age: 18, rule_version: 1, disclosure_version: "age-photo-id-v1" },
        { selling_ticket_type_id: ticket_type.id, admission_event_id: event.id, min_age: 21, rule_version: 1, disclosure_version: "age-photo-id-v1" }
      ]
    }

    expect {
      post "/api/v1/orders", params: base_checkout_payload(age_acknowledgement: conflicting_ack), as: :json
    }.not_to change { [CheckoutAttempt.count, Order.count] }

    expect(response).to have_http_status(:unprocessable_entity)
  end

  it "does not bump age_rule_version on unrelated event edits, and bumps it when an admin edits age_restriction" do
    admin = create(:user, :admin)
    expect(event.age_rule_version).to eq(1)

    patch "/api/v1/organizer/events/#{event.id}",
      params: { title: "Updated Title" },
      headers: auth_headers(admin).merge("X-Organization-Id" => event.organization_id.to_s),
      as: :json
    expect(response).to have_http_status(:ok)
    expect(event.reload.age_rule_version).to eq(1)

    patch "/api/v1/organizer/events/#{event.id}",
      params: { age_restriction: "twenty_one_plus" },
      headers: auth_headers(admin).merge("X-Organization-Id" => event.organization_id.to_s),
      as: :json
    expect(response).to have_http_status(:ok)
    expect(event.reload.age_rule_version).to eq(2)
  end

  def with_env(overrides)
    overrides.each do |key, value|
      allow(ENV).to receive(:[]).with(key).and_return(value)
    end
    yield
  ensure
    overrides.each_key do |key|
      allow(ENV).to receive(:[]).with(key).and_call_original
    end
  end
end

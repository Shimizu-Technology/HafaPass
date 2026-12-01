# frozen_string_literal: true

require "rails_helper"
require "timeout"

RSpec.describe "Checkout lock timeout", :non_transactional, type: :request do
  self.use_transactional_tests = false

  let(:event) { create(:event, :published, online_door_card_enabled: true) }
  let(:ticket_type) { create(:ticket_type, event: event, price_cents: 1_000, quantity_available: 1) }
  let(:items) { [{ ticket_type_id: ticket_type.id, quantity: 1 }] }

  before do
    clean_test_data
    @connection_lock_timeout = Order.connection.select_value("SHOW lock_timeout")
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("HAFAPASS_CHECKOUT_LOCK_TIMEOUT_MS").and_return("50")
  end

  after { clean_test_data }

  it "retries public checkout with the original key without leaving a hold or redeeming a promo" do
    promo = create(:promo_code, event: event, discount_value: 100)
    payload = { event_id: event.id, checkout_key: "a" * 64, buyer_email: "buyer@example.invalid",
      buyer_name: "Buyer", line_items: items, promo_code: promo.code, terms_accepted: true,
      terms_version: PolicyRegistry.buyer_terms[:version] }
    submit = -> { post "/api/v1/orders", params: payload, as: :json }

    while_event_locked do
      submit.call
      assert_busy
      expect(CheckoutAttempt.sole).to have_attributes(order_id: nil, lease_expires_at: be <= Time.current, status: "processing")
      expect(PromoRedemption.count).to eq(0)
    end

    submit.call
    expect(response).to have_http_status(:created), response.body
    order = event.orders.sole
    expect(order).to be_completed
    expect(order.promo_redemption).to be_finalized
    expect(ticket_type.reload.quantity_sold).to eq(1)

    while_event_locked do
      submit.call
      expect(response).to have_http_status(:created), response.body
      expect(response.parsed_body.fetch("id")).to eq(order.id)
    end
    expect(event.orders.count).to eq(1)
  end

  it "rolls back box office cash contention and records one sale on retry" do
    path = "/api/v1/organizer/events/#{event.id}/box_office"
    headers = staff_headers
    payload = { line_items: items, payment_method: "door_cash" }

    while_event_locked do
      post path, params: payload, headers: headers, as: :json
      assert_busy
    end

    post path, params: payload, headers: headers, as: :json
    expect(response).to have_http_status(:created), response.body
    order = event.orders.sole
    expect(order).to be_completed
    expect(order.payments.sole).to be_succeeded
    expect(ticket_type.reload.quantity_sold).to eq(1)

    post path, params: payload, headers: headers, as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.fetch("id")).to eq(order.id)
    expect(event.orders.count).to eq(1)
  end

  it "releases the Stripe box office lease and opens one Stripe session after retry" do
    SiteSetting.instance.update!(payment_mode: "test")
    allow(StripeService).to receive(:payment_enabled?).and_return(true)
    allow(StripeService).to receive(:platform_account_id).with("test").and_return("acct_CheckoutLockFixture")
    expect(StripeService).to receive(:create_door_checkout_session).once do |payment:, expires_at:, **|
      id = "cs_test_CheckoutLock"
      OpenStruct.new(id: id, status: "open", amount_total: payment.amount_cents, currency: "usd",
        livemode: false, expires_at: expires_at.to_i, url: "https://checkout.stripe.com/c/pay/#{id}")
    end
    path = "/api/v1/organizer/events/#{event.id}/box_office_card_sales"
    headers = staff_headers
    payload = { line_items: items, payment_method: "door_card_link" }

    while_event_locked do
      post path, params: payload, headers: headers, as: :json
      assert_busy
      expect(CheckoutAttempt.sole).to have_attributes(order_id: nil, lease_expires_at: be <= Time.current, status: "processing")
    end

    statements = []
    recorder = ->(*args) { statements << args.last[:sql] }
    ActiveSupport::Notifications.subscribed(recorder, "sql.active_record") do
      post path, params: payload, headers: headers, as: :json
    end
    expect(response).to have_http_status(:ok), response.body
    org_lock = statements.index { |sql| sql.match?(/FROM "organizations".*FOR NO KEY UPDATE/i) }
    event_lock = statements.index { |sql| sql.match?(/FROM "events".*FOR NO KEY UPDATE/i) }
    timeouts = statements.each_index.select { |index| statements[index] == "SET LOCAL lock_timeout = '50ms'" }
    expect(timeouts).to have_attributes(size: 2)
    expect(timeouts.first).to be < org_lock
    expect(org_lock).to be < timeouts.last
    expect(timeouts.last).to be < event_lock
    order = event.orders.sole
    expect(order.inventory_holds.current.sum(:quantity)).to eq(1)
    expect(order.payments.sole.stripe_checkout_session_id).to eq("cs_test_CheckoutLock")
    expect(ticket_type.reload.quantity_sold).to eq(0)

    post path, params: payload, headers: headers, as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.fetch("id")).to eq(order.id)
    expect(event.orders.count).to eq(1)
  end

  def staff_headers
    auth_headers(event.organizer_profile.user).merge("X-Organization-Id" => event.organization_id.to_s,
      "Idempotency-Key" => "box-office-#{SecureRandom.uuid}")
  end

  def assert_busy
    expect(response).to have_http_status(:service_unavailable), response.body
    expect(response.headers.fetch("Retry-After")).to eq("1")
    expect(response.parsed_body.fetch("code")).to eq("checkout_busy")
    expect(event.orders.count).to eq(0)
    expect(InventoryHold.where(event: event).count).to eq(0)
    expect(Order.connection.select_value("SHOW lock_timeout")).to eq(@connection_lock_timeout)
  end

  def while_event_locked
    event_id = event.id
    locked = Queue.new
    release = Queue.new
    holder = Thread.new do
      Order.connection_pool.with_connection do
        Event.transaction do
          Event.lock("FOR NO KEY UPDATE").find(event_id)
          locked << true
          Timeout.timeout(10) { release.pop }
        end
      end
    end
    Timeout.timeout(5) { locked.pop }
    yield
  ensure
    release << true if release
    holder&.join
  end

  def clean_test_data
    raise "Isolated test database required" unless Rails.env.test? && Order.connection_db_config.database.end_with?("_test")

    Order.connection.execute(<<~SQL)
      TRUNCATE TABLE users, organizer_profiles, events, checkout_attempts, site_settings,
        audit_logs, audit_write_failures, public_cache_generations RESTART IDENTITY CASCADE
    SQL
  end
end

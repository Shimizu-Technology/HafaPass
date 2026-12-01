# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Order recovery", type: :request do
  include ActiveJob::TestHelper

  let(:order) { create(:order, user: nil, buyer_email: "guest@example.com") }

  before do
    allow(EmailService).to receive(:send_order_recovery_async) do |matched, truncated: false, idempotency_key: nil|
      orders = Array(matched)
      primary = orders.first
      metadata = orders.size > 1 ? { "order_ids" => orders.map(&:id) } : {}
      metadata["truncated"] = true if truncated
      attrs = {
        order: primary, event: primary.event, template: "order_recovery",
        recipient: primary.buyer_email.strip.downcase, metadata: metadata
      }
      attrs[:idempotency_key] = idempotency_key if idempotency_key.present?
      create(:message_delivery, **attrs)
    end
  end

  it "returns the same response and avoids order lookups/locks for matching and non-matching requests" do
    reference = order.reference
    matching_sql = []
    miss_sql = []

    ActiveSupport::Notifications.subscribed(->(*, payload) { matching_sql << payload[:sql] }, "sql.active_record") do
      expect {
        post "/api/v1/order_lookup", params: { reference: reference, buyer_email: "guest@example.com" }
      }.to have_enqueued_job(OrderRecoveryRequestJob).with(
        email: "guest@example.com", reference: reference, request_id: kind_of(String)
      )
    end
    matching = response.parsed_body

    ActiveSupport::Notifications.subscribed(->(*, payload) { miss_sql << payload[:sql] }, "sql.active_record") do
      expect {
        post "/api/v1/order_lookup", params: { buyer_email: "nobody@example.com" }
      }.to have_enqueued_job(OrderRecoveryRequestJob).with(
        email: "nobody@example.com", reference: nil, request_id: kind_of(String)
      )
    end
    missing_email = response.parsed_body

    post "/api/v1/order_lookup", params: { reference: "HP-NOTFOUND", buyer_email: "guest@example.com" }
    missing_ref = response.parsed_body

    expect(response).to have_http_status(:accepted)
    expect(missing_ref).to eq(matching)
    expect(missing_email).to eq(matching)

    [matching_sql, miss_sql].each do |queries|
      expect(queries.grep(/FROM "orders"|FROM "message_deliveries"|pg_advisory_xact_lock/)).to be_empty
    end
  end

  it "queues recovery for a match without revoking the buyer's existing links" do
    old_token = GuestOrderAccess.issue!(order)

    perform_enqueued_jobs(only: OrderRecoveryRequestJob) do
      post "/api/v1/order_lookup", params: { reference: order.reference.downcase, buyer_email: "GUEST@example.com" }
    end

    expect(response).to have_http_status(:accepted)
    expect(EmailService).to have_received(:send_order_recovery_async)
      .with(order, idempotency_key: a_string_starting_with("order-recovery/"))
    expect(GuestOrderAccess.find(old_token)).to eq(order)
  end

  it "recovers all non-expired guest orders when only buyer_email is provided" do
    first_order = create(:order, user: nil, buyer_email: "multi@example.com", status: :completed, created_at: 2.days.ago)
    second_order = create(:order, user: nil, buyer_email: "MULTI@example.com", status: :completed, created_at: 1.hour.ago)
    create(:order, user: nil, buyer_email: "multi@example.com", status: :expired)
    create(:order, user: create(:user), buyer_email: "multi@example.com", status: :completed)
    create(:order, user: nil, buyer_email: "other@example.com", status: :completed)

    perform_enqueued_jobs(only: OrderRecoveryRequestJob) do
      post "/api/v1/order_lookup", params: { buyer_email: " Multi@Example.com " }
    end

    expect(response).to have_http_status(:accepted)
    expect(EmailService).to have_received(:send_order_recovery_async)
      .with([second_order, first_order], truncated: false, idempotency_key: a_string_starting_with("order-recovery/"))
  end

  it "renders a multi-order recovery email with each recoverable order's private access link without locking or updating orders" do
    allow(EmailService).to receive(:send_order_recovery_async).and_call_original
    event_one = create(:event, title: "Copa de Marianas")
    event_two = create(:event, title: "FD Alumni Tip-Off")
    order_one = create(:order, user: nil, event: event_one, buyer_email: "queue@example.com", status: :completed, created_at: 1.day.ago)
    order_two = create(:order, user: nil, event: event_two, buyer_email: "queue@example.com", status: :completed, created_at: 1.hour.ago)
    GuestOrderAccess.issue!(order_one)
    GuestOrderAccess.issue!(order_two)

    captured = nil
    allow(EmailService).to receive(:deliver) do |**kwargs|
      captured = kwargs
      { ok: true }
    end

    delivery = EmailService.send_order_recovery_async([order_two, order_one])
    render_sql = []
    ActiveSupport::Notifications.subscribed(->(*, payload) { render_sql << payload[:sql] }, "sql.active_record") do
      EmailService.prepare_delivery_payload(delivery)
    end

    expect(render_sql.grep(/FROM "orders".*FOR (?:UPDATE|NO KEY UPDATE|SHARE|KEY SHARE)/mi)).to be_empty
    expect(render_sql.grep(/\A\s*UPDATE "orders"/mi)).to be_empty

    expect(captured[:to]).to eq("queue@example.com")
    expect(captured[:subject]).to eq("Access your HåfaPass orders (2)")
    expect(captured[:tag]).to eq("order_recovery")
    expect(captured[:html]).to include("your most recent orders")
    expect(captured[:html]).not_to include("To recover an older order")
    expect(captured[:html]).to include("Copa de Marianas", order_one.reference, "/orders/#{order_one.id}/confirmation#guest_token=")
    expect(captured[:html]).to include("FD Alumni Tip-Off", order_two.reference, "/orders/#{order_two.id}/confirmation#guest_token=")

    tokens = captured[:html].scan(/#guest_token=([^"&]+)/).flatten.map { |t| CGI.unescape(t) }
    expect(tokens.size).to eq(2)
    expect(tokens.map { |t| GuestOrderAccess.find(t) }).to contain_exactly(order_one, order_two)
  end

  it "renders a single-order recovery email without locking or updating the order row" do
    allow(EmailService).to receive(:send_order_recovery_async).and_call_original
    GuestOrderAccess.issue!(order)

    captured = nil
    allow(EmailService).to receive(:deliver) do |**kwargs|
      captured = kwargs
      { ok: true }
    end

    delivery = EmailService.send_order_recovery_async(order)
    render_sql = []
    ActiveSupport::Notifications.subscribed(->(*, payload) { render_sql << payload[:sql] }, "sql.active_record") do
      EmailService.prepare_delivery_payload(delivery)
    end

    expect(render_sql.grep(/FROM "orders".*FOR (?:UPDATE|NO KEY UPDATE|SHARE|KEY SHARE)/mi)).to be_empty
    expect(render_sql.grep(/\A\s*UPDATE "orders"/mi)).to be_empty

    tokens = captured[:html].scan(/#guest_token=([^"&]+)/).flatten.map { |t| CGI.unescape(t) }
    expect(tokens.size).to eq(1)
    expect(GuestOrderAccess.find(tokens.first)).to eq(order)
  end

  it "caps email-only recovery at 100 orders and explains how to recover an older order by reference" do
    expect(OrderRecoveryRequestJob::MAX_RECOVERY_ORDERS).to eq(100)
    stub_const("OrderRecoveryRequestJob::MAX_RECOVERY_ORDERS", 2)
    allow(EmailService).to receive(:send_order_recovery_async).and_call_original

    oldest = create(:order, user: nil, buyer_email: "capped@example.com", status: :completed, created_at: 3.days.ago)
    middle = create(:order, user: nil, buyer_email: "capped@example.com", status: :completed, created_at: 2.days.ago)
    newest = create(:order, user: nil, buyer_email: "capped@example.com", status: :completed, created_at: 1.day.ago)

    captured = nil
    allow(EmailService).to receive(:deliver) do |**kwargs|
      captured = kwargs
      { ok: true }
    end

    perform_enqueued_jobs(only: OrderRecoveryRequestJob) do
      post "/api/v1/order_lookup", params: { buyer_email: "capped@example.com" }
    end

    delivery = MessageDelivery.where(template: "order_recovery", recipient: "capped@example.com").last
    expect(delivery.metadata["order_ids"]).to eq([newest.id, middle.id])
    expect(delivery.metadata["truncated"]).to be(true)

    EmailService.prepare_delivery_payload(delivery)

    expect(captured[:html]).to include(newest.reference, middle.reference)
    expect(captured[:html]).not_to include(oldest.reference)
    expect(captured[:html]).to include("Showing your 2 most recent guest orders.")
    expect(captured[:html]).to include("To recover an older order, enter your email and its order reference")
    expect(captured[:html]).to include("/orders/recover")
  end

  it "includes guest orders whose stored email has surrounding spaces in the list email" do
    allow(EmailService).to receive(:send_order_recovery_async).and_call_original
    padded = create(:order, user: nil, buyer_email: "  padded@example.com ", status: :completed, created_at: 1.day.ago)
    plain = create(:order, user: nil, buyer_email: "padded@example.com", status: :completed, created_at: 1.hour.ago)
    GuestOrderAccess.issue!(padded)
    GuestOrderAccess.issue!(plain)
    captured = nil
    allow(EmailService).to receive(:deliver) do |**kwargs|
      captured = kwargs
      { ok: true }
    end

    delivery = EmailService.send_order_recovery_async([plain, padded])
    EmailService.prepare_delivery_payload(delivery)

    expect(captured[:html]).to include(padded.reference, plain.reference)
  end

  it "refuses oversized JSON and form bodies in middleware before Rails parses parameters" do
    expect_any_instance_of(Api::V1::OrderRecoveryController).not_to receive(:create)
    expect_any_instance_of(ActionDispatch::Request).not_to receive(:request_parameters)
    expect(JSON).not_to receive(:parse)

    post "/api/v1/order_lookup",
      params: { buyer_email: "big@example.com", padding: "x" * 17_000 }.to_json,
      headers: { "CONTENT_TYPE" => "application/json" }

    expect(response).to have_http_status(:content_too_large)
    expect(OrderRecoveryRequestJob).not_to have_been_enqueued

    post "//api/v1/order_lookup",
      params: "buyer_email=big%40example.com&padding=#{'x' * 17_000}",
      headers: { "CONTENT_TYPE" => "application/x-www-form-urlencoded" }

    expect(response).to have_http_status(:content_too_large)
    expect(OrderRecoveryRequestJob).not_to have_been_enqueued
  end

  it "locks advisory, then events FOR KEY SHARE, then orders FOR UPDATE, before inserting MessageDelivery" do
    statements = []
    callback = ->(*, payload) { statements << payload[:sql] }
    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
      OrderRecoveryRequestJob.perform_now(email: order.buyer_email)
    end

    advisory = statements.index { |sql| sql.include?("pg_advisory_xact_lock") }
    event_lock = statements.index { |sql| sql.match?(/FROM "events".*FOR KEY SHARE/m) }
    order_lock = statements.index { |sql| sql.match?(/FROM "orders".*FOR UPDATE/m) }
    delivery_insert = statements.index { |sql| sql.include?('INSERT INTO "message_deliveries"') }
    expect(advisory).not_to be_nil
    expect(event_lock).not_to be_nil
    expect(order_lock).not_to be_nil
    expect(delivery_insert).not_to be_nil
    expect(advisory).to be < event_lock
    expect(event_lock).to be < order_lock
    expect(order_lock).to be < delivery_insert
  end

  it "enforces a per-email cooldown across orders even after the first delivery is marked delivered" do
    order_one = create(:order, user: nil, buyer_email: "cooldown@example.com")
    order_two = create(:order, user: nil, buyer_email: "cooldown@example.com")

    perform_enqueued_jobs(only: OrderRecoveryRequestJob) do
      post "/api/v1/order_lookup", params: { reference: order_one.reference, buyer_email: "cooldown@example.com" }
    end
    expect(response).to have_http_status(:accepted)
    expect(EmailService).to have_received(:send_order_recovery_async).once

    MessageDelivery.where(template: "order_recovery", recipient: "cooldown@example.com").update_all(status: MessageDelivery.statuses[:delivered])

    perform_enqueued_jobs(only: OrderRecoveryRequestJob) do
      post "/api/v1/order_lookup", params: { reference: order_two.reference, buyer_email: "COOLDOWN@example.com" }
    end
    expect(response).to have_http_status(:accepted)
    expect(EmailService).to have_received(:send_order_recovery_async).once
  end

  it "restores access with a fresh link version after the buyer's links were revoked" do
    revoked_token = GuestOrderAccess.issue!(order)
    GuestOrderAccess.revoke!(order)

    perform_enqueued_jobs(only: OrderRecoveryRequestJob) do
      post "/api/v1/order_lookup", params: { reference: order.reference, buyer_email: order.buyer_email }
    end

    expect(response).to have_http_status(:accepted)
    expect(order.reload.guest_access_revoked_at).to be_nil
    expect(GuestOrderAccess.find(revoked_token)).to be_nil
    expect(GuestOrderAccess.find(GuestOrderAccess.issue!(order))).to eq(order)
  end

  it "does not issue guest recovery for an account-owned order" do
    owned = create(:order, user: create(:user), buyer_email: "member@example.com")

    perform_enqueued_jobs(only: OrderRecoveryRequestJob) do
      post "/api/v1/order_lookup", params: { reference: owned.reference, buyer_email: owned.buyer_email }
    end

    expect(response).to have_http_status(:accepted)
    expect(EmailService).not_to have_received(:send_order_recovery_async)
  end

  it "keeps the response enumeration-safe when job enqueueing fails" do
    allow(OrderRecoveryRequestJob).to receive(:perform_later).and_raise(StandardError, "queue unavailable")

    post "/api/v1/order_lookup", params: { reference: order.reference, buyer_email: order.buyer_email }

    expect(response).to have_http_status(:accepted)
    expect(response.parsed_body).to eq(
      "message" => "If those details match an order, a secure access link has been sent."
    )
  end

  describe "body-only parameter precedence between Rack::Attack and the controller" do
    it "reads only the JSON body and throttles the exact email that receives mail when query params conflict" do
      body_order = create(:order, user: nil, buyer_email: "json-body@example.com")
      create(:order, user: nil, buyer_email: "query-victim@example.com")

      3.times do |i|
        perform_enqueued_jobs(only: OrderRecoveryRequestJob) do
          post "/api/v1/order_lookup?buyer_email=query-victim@example.com",
            params: { buyer_email: "json-body@example.com" }.to_json,
            headers: { "CONTENT_TYPE" => "application/json", "REMOTE_ADDR" => "198.51.100.#{10 + i}" }
        end
        expect(response).to have_http_status(:accepted)
      end

      # 4th request for the same JSON body email is throttled across IPs.
      post "/api/v1/order_lookup?buyer_email=query-victim@example.com",
        params: { buyer_email: "json-body@example.com" }.to_json,
        headers: { "CONTENT_TYPE" => "application/json", "REMOTE_ADDR" => "198.51.100.14" }
      expect(response).to have_http_status(:too_many_requests)

      # Mail was only ever queued for the body email, never the query-string email.
      expect(EmailService).to have_received(:send_order_recovery_async)
        .with(body_order, idempotency_key: a_string_starting_with("order-recovery/"))
      expect(MessageDelivery.where(recipient: "query-victim@example.com")).not_to exist
    end

    it "reads only the form body and throttles the exact email that receives mail when query params conflict" do
      body_order = create(:order, user: nil, buyer_email: "form-body@example.com")
      create(:order, user: nil, buyer_email: "query-victim-form@example.com")

      3.times do |i|
        perform_enqueued_jobs(only: OrderRecoveryRequestJob) do
          post "/api/v1/order_lookup?buyer_email=query-victim-form@example.com",
            params: "buyer_email=form-body%40example.com",
            headers: { "CONTENT_TYPE" => "application/x-www-form-urlencoded", "REMOTE_ADDR" => "198.51.100.#{30 + i}" }
        end
        expect(response).to have_http_status(:accepted)
      end

      post "/api/v1/order_lookup?buyer_email=query-victim-form@example.com",
        params: "buyer_email=form-body%40example.com",
        headers: { "CONTENT_TYPE" => "application/x-www-form-urlencoded", "REMOTE_ADDR" => "198.51.100.34" }
      expect(response).to have_http_status(:too_many_requests)

      expect(EmailService).to have_received(:send_order_recovery_async)
        .with(body_order, idempotency_key: a_string_starting_with("order-recovery/"))
      expect(MessageDelivery.where(recipient: "query-victim-form@example.com")).not_to exist
    end

    it "increments all three order-recovery throttles when posted with repeated slashes" do
      ip = "198.51.100.88"
      email = "double-slash@example.com"

      post "//api/v1/order_lookup",
        params: { buyer_email: email }.to_json,
        headers: { "CONTENT_TYPE" => "application/json", "REMOTE_ADDR" => ip }
      expect(response).to have_http_status(:accepted)

      throttle_data = request.env.fetch("rack.attack.throttle_data")
      expect(throttle_data.dig("order-recovery/ip", :count)).to eq(1)
      expect(throttle_data.dig("order-recovery/ip-email", :count)).to eq(1)
      expect(throttle_data.dig("order-recovery/email", :count)).to eq(1)

      post "///api//v1///order_lookup//",
        params: { buyer_email: email }.to_json,
        headers: { "CONTENT_TYPE" => "application/json", "REMOTE_ADDR" => ip }
      expect(response).to have_http_status(:accepted)

      throttle_data = request.env.fetch("rack.attack.throttle_data")
      expect(throttle_data.dig("order-recovery/ip", :count)).to eq(2)
      expect(throttle_data.dig("order-recovery/ip-email", :count)).to eq(2)
      expect(throttle_data.dig("order-recovery/email", :count)).to eq(2)

      post "//api/v1/order_lookup",
        params: { buyer_email: email }.to_json,
        headers: { "CONTENT_TYPE" => "application/json", "REMOTE_ADDR" => ip }
      expect(response).to have_http_status(:accepted)

      post "//api/v1/order_lookup",
        params: { buyer_email: email }.to_json,
        headers: { "CONTENT_TYPE" => "application/json", "REMOTE_ADDR" => ip }
      expect(response).to have_http_status(:too_many_requests)
    end

    it "enforces identical route, body-limit, and throttle boundaries for canonical, repeated-slash, format, and exotic suffix paths" do
      ip = "198.51.100.91"
      email = "boundary@example.com"

      # Canonical path is routed, size-limited, and counted by all three throttles.
      post "/api/v1/order_lookup",
        params: { buyer_email: email }.to_json,
        headers: { "CONTENT_TYPE" => "application/json", "REMOTE_ADDR" => ip }
      expect(response).to have_http_status(:accepted)
      throttle_data = request.env.fetch("rack.attack.throttle_data")
      expect(throttle_data.dig("order-recovery/ip", :count)).to eq(1)
      expect(throttle_data.dig("order-recovery/ip-email", :count)).to eq(1)
      expect(throttle_data.dig("order-recovery/email", :count)).to eq(1)

      # Repeated-slash path shares the same route, size-limit, and throttle buckets.
      post "//api/v1/order_lookup",
        params: { buyer_email: email }.to_json,
        headers: { "CONTENT_TYPE" => "application/json", "REMOTE_ADDR" => ip }
      expect(response).to have_http_status(:accepted)
      throttle_data = request.env.fetch("rack.attack.throttle_data")
      expect(throttle_data.dig("order-recovery/ip", :count)).to eq(2)
      expect(throttle_data.dig("order-recovery/ip-email", :count)).to eq(2)
      expect(throttle_data.dig("order-recovery/email", :count)).to eq(2)

      # Format suffixes and exotic suffixes are consistently 404 (never routed to the controller).
      expect_any_instance_of(Api::V1::OrderRecoveryController).not_to receive(:create)
      %w[
        /api/v1/order_lookup.json
        /api/v1/order_lookup.foo-bar
        /api/v1/order_lookup.foo_bar
        /api/v1/order_lookup.json+v1
      ].each do |unrouted_path|
        expect(OrderRecoveryBodyLimit.match?("REQUEST_METHOD" => "POST", "PATH_INFO" => unrouted_path)).to be(false)

        expect {
          post unrouted_path,
            params: { buyer_email: email }.to_json,
            headers: { "CONTENT_TYPE" => "application/json", "REMOTE_ADDR" => ip }
        }.not_to have_enqueued_job(OrderRecoveryRequestJob)
        expect(response).to have_http_status(:not_found), "expected #{unrouted_path} to return 404"
      end
    end

    it "ignores a query-string-only email with no request body" do
      create(:order, user: nil, buyer_email: "query-only@example.com")

      perform_enqueued_jobs(only: OrderRecoveryRequestJob) do
        post "/api/v1/order_lookup?buyer_email=query-only@example.com",
          headers: { "REMOTE_ADDR" => "198.51.100.50" }
      end

      expect(response).to have_http_status(:accepted)
      expect(EmailService).not_to have_received(:send_order_recovery_async)
    end
  end

  describe "Rack::Attack throttling" do
    let(:rack_app) { Rack::Attack.new(->(_env) { [202, {}, []] }) }

    def call_lookup(ip:, email:)
      rack_app.call(
        Rack::MockRequest.env_for(
          "/api/v1/order_lookup",
          method: "POST",
          "REMOTE_ADDR" => ip,
          "CONTENT_TYPE" => "application/json",
          input: { buyer_email: email }.to_json
        )
      ).first
    end

    it "lets an empty JSON body through to the controller instead of raising" do
      status = rack_app.call(
        Rack::MockRequest.env_for("/api/v1/order_lookup", method: "POST", "REMOTE_ADDR" => "203.0.113.9",
          "CONTENT_TYPE" => "application/json", input: "")
      ).first
      expect(status).to eq(202)
    end

    it "allows a queue of distinct buyers on shared venue Wi-Fi / CGNAT IP without throttling at the 6th buyer" do
      10.times do |i|
        expect(call_lookup(ip: "203.0.113.10", email: "buyer#{i}@example.com")).to eq(202)
      end
    end

    it "throttles repeated requests for the same normalized email on one IP and across IPs" do
      expect(call_lookup(ip: "203.0.113.20", email: "repeat@example.com")).to eq(202)
      expect(call_lookup(ip: "203.0.113.21", email: " REPEAT@example.com ")).to eq(202)
      expect(call_lookup(ip: "203.0.113.22", email: "repeat@example.com")).to eq(202)
      expect(call_lookup(ip: "203.0.113.23", email: "repeat@example.com")).to eq(429)
    end

    it "keys the IP + email throttle on IP and normalized email" do
      throttle = Rack::Attack.throttles.fetch("order-recovery/ip-email")
      req = Rack::Attack::Request.new(
        Rack::MockRequest.env_for(
          "/api/v1/order_lookup",
          method: "POST",
          "REMOTE_ADDR" => "198.51.100.77",
          "CONTENT_TYPE" => "application/json",
          input: { buyer_email: "  Buyer@Example.com " }.to_json
        )
      )
      expect(throttle.block.call(req)).to eq("198.51.100.77:buyer@example.com")
    end
  end

  describe OrderRecoveryBodyLimit do
    let(:downstream) { instance_double(Proc, call: [202, {}, ["ok"]]) }
    let(:middleware) { described_class.new(downstream, max_bytes: 16_384) }

    it "rejects based on Content-Length without reading rack.input" do
      unread_input = double("rack.input")
      expect(unread_input).not_to receive(:read)
      expect(downstream).not_to receive(:call)

      status, = middleware.call(
        "REQUEST_METHOD" => "POST",
        "PATH_INFO" => "//api/v1/order_lookup",
        "CONTENT_LENGTH" => "20000",
        "rack.input" => unread_input
      )
      expect(status).to eq(413)
    end

    it "reads at most limit + 1 bytes when Content-Length is absent and returns 413" do
      bytes_read = 0
      chunked_input = Object.new
      chunked_input.define_singleton_method(:read) do |limit = nil|
        bytes_read += limit.to_i
        "a" * limit.to_i
      end
      expect(downstream).not_to receive(:call)

      status, = middleware.call(
        "REQUEST_METHOD" => "POST",
        "PATH_INFO" => "/api/v1/order_lookup",
        "rack.input" => chunked_input
      )
      expect(status).to eq(413)
      expect(bytes_read).to eq(16_385)
    end

    it "rewinds rack.input and forwards valid bodies within the limit" do
      payload = { buyer_email: "ok@example.com" }.to_json
      received_body = nil
      passthrough = described_class.new(->(env) { received_body = env["rack.input"].read; [202, {}, []] })

      status, = passthrough.call(
        "REQUEST_METHOD" => "POST",
        "PATH_INFO" => "/api/v1/order_lookup",
        "CONTENT_LENGTH" => payload.bytesize.to_s,
        "rack.input" => StringIO.new(payload)
      )
      expect(status).to eq(202)
      expect(received_body).to eq(payload)
    end
  end
end

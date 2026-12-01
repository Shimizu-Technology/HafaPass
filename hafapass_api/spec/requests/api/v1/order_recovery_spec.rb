require "rails_helper"

RSpec.describe "Order recovery", type: :request do
  let(:order) { create(:order, user: nil, buyer_email: "guest@example.com") }

  before do
    allow(EmailService).to receive(:send_order_recovery_async) do |matched|
      orders = Array(matched)
      primary = orders.first
      metadata = orders.size > 1 ? { "order_ids" => orders.map(&:id) } : {}
      create(:message_delivery, order: primary, template: "order_recovery",
        recipient: primary.buyer_email.downcase, metadata: metadata)
    end
  end

  it "returns the same response for matching and non-matching details" do
    post "/api/v1/order_lookup", params: { reference: order.reference, buyer_email: "guest@example.com" }
    matching = response.parsed_body

    post "/api/v1/order_lookup", params: { reference: "HP-NOTFOUND", buyer_email: "guest@example.com" }
    missing_ref = response.parsed_body

    post "/api/v1/order_lookup", params: { buyer_email: "nobody@example.com" }
    missing_email = response.parsed_body

    expect(response).to have_http_status(:accepted)
    expect(missing_ref).to eq(matching)
    expect(missing_email).to eq(matching)
  end

  it "queues recovery for a match without revoking the buyer's existing links" do
    old_token = GuestOrderAccess.issue!(order)

    post "/api/v1/order_lookup", params: { reference: order.reference.downcase, buyer_email: "GUEST@example.com" }

    expect(response).to have_http_status(:accepted)
    expect(EmailService).to have_received(:send_order_recovery_async).with(order)
    expect(GuestOrderAccess.find(old_token)).to eq(order)
  end

  it "recovers all non-expired guest orders when only buyer_email is provided" do
    first_order = create(:order, user: nil, buyer_email: "multi@example.com", status: :completed, created_at: 2.days.ago)
    second_order = create(:order, user: nil, buyer_email: "MULTI@example.com", status: :completed, created_at: 1.hour.ago)
    create(:order, user: nil, buyer_email: "multi@example.com", status: :expired)
    create(:order, user: create(:user), buyer_email: "multi@example.com", status: :completed)
    create(:order, user: nil, buyer_email: "other@example.com", status: :completed)

    post "/api/v1/order_lookup", params: { buyer_email: " Multi@Example.com " }

    expect(response).to have_http_status(:accepted)
    expect(EmailService).to have_received(:send_order_recovery_async).with([second_order, first_order])
  end

  it "renders a multi-order recovery email with each recoverable order's private access link" do
    allow(EmailService).to receive(:send_order_recovery_async).and_call_original
    event_one = create(:event, title: "Copa de Marianas")
    event_two = create(:event, title: "FD Alumni Tip-Off")
    order_one = create(:order, user: nil, event: event_one, buyer_email: "queue@example.com", status: :completed, created_at: 1.day.ago)
    order_two = create(:order, user: nil, event: event_two, buyer_email: "queue@example.com", status: :completed, created_at: 1.hour.ago)

    captured = nil
    allow(EmailService).to receive(:deliver) do |**kwargs|
      captured = kwargs
      { ok: true }
    end

    delivery = EmailService.send_order_recovery_async([order_two, order_one])
    EmailService.prepare_delivery_payload(delivery)

    expect(captured[:to]).to eq("queue@example.com")
    expect(captured[:subject]).to eq("Access your HåfaPass orders (2)")
    expect(captured[:tag]).to eq("order_recovery")
    expect(captured[:html]).to include("Copa de Marianas", order_one.reference, "/orders/#{order_one.id}/confirmation#guest_token=")
    expect(captured[:html]).to include("FD Alumni Tip-Off", order_two.reference, "/orders/#{order_two.id}/confirmation#guest_token=")

    tokens = captured[:html].scan(/#guest_token=([^"&]+)/).flatten.map { |t| CGI.unescape(t) }
    expect(tokens.size).to eq(2)
    expect(tokens.map { |t| GuestOrderAccess.find(t) }).to contain_exactly(order_one, order_two)
  end

  it "includes guest orders whose stored email has surrounding spaces in the list email" do
    allow(EmailService).to receive(:send_order_recovery_async).and_call_original
    padded = create(:order, user: nil, buyer_email: "  padded@example.com ", status: :completed, created_at: 1.day.ago)
    plain = create(:order, user: nil, buyer_email: "padded@example.com", status: :completed, created_at: 1.hour.ago)
    captured = nil
    allow(EmailService).to receive(:deliver) do |**kwargs|
      captured = kwargs
      { ok: true }
    end

    delivery = EmailService.send_order_recovery_async([plain, padded])
    EmailService.prepare_delivery_payload(delivery)

    expect(captured[:html]).to include(padded.reference, plain.reference)
  end

  it "refuses a request body larger than the throttle reads" do
    post "/api/v1/order_lookup",
      params: { buyer_email: "big@example.com", padding: "x" * 17_000 }.to_json,
      headers: { "CONTENT_TYPE" => "application/json" }

    expect(response).to have_http_status(:content_too_large)
    expect(EmailService).not_to have_received(:send_order_recovery_async)
  end

  it "takes the per-email advisory lock before locking orders" do
    statements = []
    callback = ->(*, payload) { statements << payload[:sql] }
    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
      post "/api/v1/order_lookup", params: { buyer_email: order.buyer_email }
    end

    advisory = statements.index { |sql| sql.include?("pg_advisory_xact_lock") }
    order_lock = statements.index { |sql| sql.match?(/FROM "orders".*FOR UPDATE/m) }
    expect(advisory).not_to be_nil
    expect(order_lock).not_to be_nil
    expect(advisory).to be < order_lock
  end

  it "enforces a per-email cooldown so one inbox cannot be spammed across orders" do
    order_one = create(:order, user: nil, buyer_email: "cooldown@example.com")
    order_two = create(:order, user: nil, buyer_email: "cooldown@example.com")

    post "/api/v1/order_lookup", params: { reference: order_one.reference, buyer_email: "cooldown@example.com" }
    expect(response).to have_http_status(:accepted)
    expect(EmailService).to have_received(:send_order_recovery_async).once

    post "/api/v1/order_lookup", params: { reference: order_two.reference, buyer_email: "COOLDOWN@example.com" }
    expect(response).to have_http_status(:accepted)
    expect(EmailService).to have_received(:send_order_recovery_async).once
  end

  it "restores access with a fresh link version after the buyer's links were revoked" do
    revoked_token = GuestOrderAccess.issue!(order)
    GuestOrderAccess.revoke!(order)

    post "/api/v1/order_lookup", params: { reference: order.reference, buyer_email: order.buyer_email }

    expect(response).to have_http_status(:accepted)
    expect(order.reload.guest_access_revoked_at).to be_nil
    expect(GuestOrderAccess.find(revoked_token)).to be_nil
    expect(GuestOrderAccess.find(GuestOrderAccess.issue!(order))).to eq(order)
  end

  it "does not issue guest recovery for an account-owned order" do
    owned = create(:order, user: create(:user), buyer_email: "member@example.com")

    post "/api/v1/order_lookup", params: { reference: owned.reference, buyer_email: owned.buyer_email }

    expect(response).to have_http_status(:accepted)
    expect(EmailService).not_to have_received(:send_order_recovery_async)
  end

  it "keeps the response enumeration-safe when the delivery queue fails" do
    allow(EmailService).to receive(:send_order_recovery_async).and_raise(StandardError, "queue unavailable")

    post "/api/v1/order_lookup", params: { reference: order.reference, buyer_email: order.buyer_email }

    expect(response).to have_http_status(:accepted)
    expect(response.parsed_body).to eq(
      "message" => "If those details match an order, a secure access link has been sent."
    )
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
end

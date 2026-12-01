# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Pro-rated pass refunds for a cancelled included night", type: :request do
  include ActiveJob::TestHelper

  let(:owner) { create(:user) }
  let(:profile) { create(:organizer_profile, user: owner) }
  let(:org) { profile.organization }
  let(:owner_headers) { auth_headers(owner).merge("X-Organization-Id" => org.id.to_s) }

  let(:pass_event) do
    create(:event, :published, organizer_profile: profile, organization: org,
      title: "FD Alumni Pass", max_capacity: 100, starts_at: 2.days.from_now, ends_at: 10.days.from_now)
  end
  let(:nights) do
    (1..3).map do |number|
      create(:event, :published, organizer_profile: profile, organization: org, title: "Night #{number}",
        max_capacity: 50, starts_at: (number + 1).days.from_now, ends_at: (number + 1).days.from_now + 3.hours)
    end
  end
  let(:pass_tt) { create(:ticket_type, event: pass_event, name: "Tourney Pass", price_cents: 5000, quantity_available: 50) }
  let(:free_pass_tt) { create(:ticket_type, event: pass_event, name: "Comp Pass", price_cents: 0, quantity_available: 50) }

  before do
    allow(EmailService).to receive(:send_order_confirmation_async)
    allow(EmailService).to receive(:send_refund_notification_async)
    allow(StripeService).to receive(:payment_enabled?).and_return(true)
    allow(StripeService).to receive(:create_payment_intent) do |order, **|
      OpenStruct.new(id: "pi_night_#{order.id}", client_secret: "cs_night_#{order.id}",
        allowed_payment_method_types: ["card"], payment_method_types: ["card"])
    end
    allow(StripeService).to receive(:refund_payment) do |_pi, amount_cents:, **|
      OpenStruct.new(id: "re_night_#{SecureRandom.hex(6)}", status: "succeeded", amount: amount_cents, currency: "usd")
    end
    allow(StripeService).to receive(:verify_payment_context!).and_return(true)
    [pass_tt, free_pass_tt].each do |ticket_type|
      nights.each_with_index do |night, index|
        TicketTypeIncludedEvent.create!(ticket_type: ticket_type, included_event: night, position: index)
      end
    end
  end

  def buy_pass(ticket_type: pass_tt, quantity: 1, email: "fan@example.com", payment_required: true)
    checkout = Commerce::OrderCreator.call(event: pass_event, line_items: [{ ticket_type_id: ticket_type.id, quantity: quantity }],
      buyer_email: email, buyer_name: "Pass Fan", payment_required: payment_required)
    if payment_required
      Commerce::OrderLifecycle.complete!(checkout.order, payment: checkout.payment,
        provider_amount_cents: checkout.payment.amount_cents, provider_currency: checkout.payment.currency)
    end
    checkout.order.reload
  end

  def preview(night)
    get "/api/v1/organizer/events/#{night.id}/cancellation_refunds", headers: owner_headers
    expect(response).to have_http_status(:ok)
    response.parsed_body.fetch("preview")
  end

  def cancel_night(night)
    shown = preview(night)
    perform_enqueued_jobs(only: EventCancellationRefundJob) do
      post "/api/v1/organizer/events/#{night.id}/cancel", headers: owner_headers,
        params: { reason: "Gym closed", refund_count: shown["count"], refund_total_cents: shown["total_cents"] }
    end
    expect(response).to have_http_status(:ok), response.body
    shown
  end

  def parent_of(order)
    order.tickets.find_by!(parent_ticket_id: nil)
  end

  def pass_refunds(order)
    order.reload.refunds.where(reason: Passes::NightRefunds::REASON).order(:id).to_a
  end

  it "refunds each holder a third of the pass, keeps the other nights, and pauses pass sales" do
    order = buy_pass
    parent = parent_of(order)
    price = parent.price_share_cents
    expect(order.service_fee_cents).to be_positive
    expect(price).to eq(order.total_cents)

    shown = cancel_night(nights.first)
    expect(shown).to include("count" => 1, "total_cents" => price / 3, "order_count" => 0)
    expect(shown.fetch("pass")).to include("holder_count" => 1, "ticket_count" => 1, "total_cents" => price / 3,
      "refunds_enabled" => true, "withheld_holder_count" => 0)
    expect(shown.dig("pass", "ticket_types").map { |type| type["id"] }).to eq([pass_tt.id, free_pass_tt.id])
    expect(shown.dig("pass", "ticket_types").first).to include("name" => "Tourney Pass", "event_title" => "FD Alumni Pass",
      "sales_paused" => false)

    refund = pass_refunds(order).sole
    expect(refund).to be_succeeded
    expect(refund.amount_cents).to eq(price / 3)
    expect(refund.pass_night_shares).to eq(parent.id => price / 3)
    expect(refund.preserves_tickets?).to be(true)
    expect(StripeService).to have_received(:refund_payment).with(order.payments.first.provider_payment_id,
      hash_including(amount_cents: price / 3))
    expect(EmailService).to have_received(:send_refund_notification_async).with(order, refund: refund)

    # The fee comes back in the same proportion as the price.
    item = refund.refund_items.sole
    expect(item.order_item).to eq(order.order_items.sole)
    expect(item.fee_cents).to eq((order.service_fee_cents / 3.0).round).or eq(order.service_fee_cents / 3)
    expect(item.organizer_proceeds_cents + item.fee_cents + item.organizer_fee_cents + item.tax_cents).to eq(price / 3)

    expect(order).to be_partially_refunded
    expect(parent.reload).to be_issued
    children = parent.child_tickets.includes(:event).sort_by { |child| child.event.starts_at }
    expect(children.map(&:status)).to eq(%w[cancelled issued issued])
    expect(parent.refundable_cents).to eq(price - (price / 3))

    run_item = nights.first.event_cancellation_refund_run.pass_items.sole
    expect(run_item).to have_attributes(kind: "pass_night", status: "refunded", amount_cents: price / 3,
      pass_ticket_shares: { parent.id.to_s => price / 3 })
    expect(nights.first.event_cancellation_refund_run.reload).to be_completed

    expect(pass_tt.reload).to be_sales_paused
    expect(pass_tt.sales_pause_reason).to include("Night 1", "Review the pass price")
    expect(pass_tt.on_sale?).to be(false)
    expect(AuditLog.where(action: "ticket_type.pass_sales_paused", auditable: pass_tt).count).to eq(1)
    expect(AuditLog.find_by!(action: "event.pass_night_refunds_prepared", auditable: nights.first).metadata)
      .to include("holder_count" => 1, "total_cents" => price / 3)

    expect { buy_pass(email: "late@example.com") }.to raise_error(Commerce::OrderCreator::SalesClosed, /not currently on sale/)
  end

  it "tells the pass buyer which night was cancelled, what came back to the card, and that the other nights stay valid" do
    allow(EmailService).to receive(:send_refund_notification_async).and_call_original
    allow(MessageDeliveryJob).to receive(:perform_later)
    order = buy_pass
    share = parent_of(order).price_share_cents / 3
    cancel_night(nights.first)
    refund = pass_refunds(order).sole

    delivery = MessageDelivery.find_by!(order: order, template: "refund_notification")
    payload = EmailService.prepare_delivery_payload(delivery)
    amount = format("$%.2f", share / 100.0)
    expect(payload.fetch("subject")).to eq("Pass night cancelled — #{amount} refunded for Night 1")
    text = Nokogiri::HTML(payload.fetch("html")).text.squish
    expect(text).to include("Night 1 was cancelled", "one of the nights in your FD Alumni Pass pass",
      "We refunded #{amount}", "Your other FD Alumni Pass nights are still valid",
      "Your refund of #{amount} usually appears on your original card")
    expect(delivery.metadata).to eq("refund_id" => refund.id)
  end

  it "refunds exactly the full pass once every night is cancelled, whatever the rounding" do
    pass_tt.update!(price_cents: 5001)
    order = buy_pass
    parent = parent_of(order)
    price = parent.price_share_cents
    base = price / 3

    cancel_night(nights.second)
    cancel_night(nights.third)
    expect(pass_refunds(order).map(&:amount_cents)).to eq([base, base])
    expect(order).to be_partially_refunded

    shown = cancel_night(nights.first)
    expect(shown.dig("pass", "total_cents")).to eq(price - (2 * base))
    expect(pass_refunds(order).map(&:amount_cents)).to eq([base, base, price - (2 * base)])
    expect(pass_refunds(order).sum(&:amount_cents)).to eq(price)
    expect(order.reload).to be_refunded
    expect(order.refunded_cents).to eq(order.total_cents)
    expect(parent.reload).to be_cancelled
    expect(pass_refunds(order).last.preserves_tickets?).to be(false)

    # Cancelling the pass event afterwards finds nothing left to return.
    expect(EventCancellationRefunds.balance_cents(order)).to eq(0)
  end

  it "refunds a multi-pass order per pass and caps shares by what earlier nights already claimed" do
    order = buy_pass(quantity: 2)
    parents = order.tickets.where(parent_ticket_id: nil).order(:id).to_a
    shares = parents.to_h { |parent| [parent.id, parent.price_share_cents / 3] }

    cancel_night(nights.first)
    expect(pass_refunds(order).sole.pass_night_shares).to eq(shares)
    expect(pass_refunds(order).sole.amount_cents).to eq(shares.values.sum)
  end

  it "skips passes already refunded and still refunds the rest" do
    refunded = buy_pass(email: "refunded@example.com")
    kept = buy_pass(email: "kept@example.com")
    Commerce::RefundCreator.call(order: refunded, tickets: [parent_of(refunded)], reason: "requested_by_customer",
      requested_by: owner, idempotency_key: "refund-whole-pass")
    expect(parent_of(refunded).reload).to be_cancelled

    shown = cancel_night(nights.first)
    expect(shown.dig("pass", "holder_count")).to eq(1)
    expect(pass_refunds(refunded)).to be_empty
    expect(pass_refunds(kept).sole.amount_cents).to eq(parent_of(kept).price_share_cents / 3)
  end

  it "returns only the rest of the pass when the buyer refunds the pass after a night was refunded" do
    order = buy_pass
    parent = parent_of(order)
    price = parent.price_share_cents
    cancel_night(nights.first)

    options = Commerce::OrganizerRefundOptions.call(order.reload)
    expect(options[:tickets].find { |ticket| ticket[:id] == parent.id }[:refundable_cents]).to eq(price - (price / 3))

    refund = Commerce::RefundCreator.call(order: order, tickets: [parent.reload], reason: "requested_by_customer",
      requested_by: owner, idempotency_key: "rest-of-pass", organizer_initiated: true)
    expect(refund.amount_cents).to eq(price - (price / 3))
    expect(order.reload.refunded_cents).to eq(price)
    expect(order).to be_refunded
  end

  it "refunds the buyer's card for a pass transferred to someone else" do
    order = buy_pass
    parent = parent_of(order)
    holder = create(:user, email: "friend@example.com")
    parent.update_columns(holder_user_id: holder.id, holder_email: holder.email)

    cancel_night(nights.first)
    refund = pass_refunds(order).sole
    expect(refund.amount_cents).to eq(parent.price_share_cents / 3)
    expect(EmailService).to have_received(:send_refund_notification_async).with(order, refund: refund)
  end

  it "gives free and comp passes no money but still voids the night" do
    order = buy_pass(ticket_type: free_pass_tt, payment_required: false)
    expect(order.total_cents).to eq(0)

    shown = cancel_night(nights.first)
    expect(shown.fetch("pass")).to include("holder_count" => 0, "free_holder_count" => 1, "total_cents" => 0)
    expect(nights.first.event_cancellation_refund_run.pass_items).to be_empty
    expect(parent_of(order).child_tickets.find_by!(event: nights.first)).to be_cancelled
    expect(free_pass_tt.reload).to be_sales_paused
  end

  it "sends cash pass holders to the cash-return items and records their share" do
    order = buy_pass
    order.update_columns(payment_method: "door_cash", created_at: 1.hour.ago)
    Payment.where(order_id: order.id).update_all(provider: "door_cash", provider_payment_id: "cash_pass_#{order.id}")
    parent = parent_of(order)
    share = parent.price_share_cents / 3

    shown = cancel_night(nights.first)
    expect(shown.dig("pass", "cash_count")).to eq(1)
    item = nights.first.event_cancellation_refund_run.pass_items.sole
    expect(item).to have_attributes(kind: "pass_night", status: "needs_manual", amount_cents: share)
    expect(StripeService).not_to have_received(:refund_payment)

    post "/api/v1/organizer/events/#{nights.first.id}/cancellation_refunds/#{order.id}/mark_cash_refunded",
      headers: owner_headers, params: { reference: "Envelope 12", returned_at: Time.current.iso8601 }
    expect(response).to have_http_status(:ok), response.body
    refund = order.reload.refunds.sole
    expect(refund).to have_attributes(reason: Passes::NightRefunds::CASH_REASON, amount_cents: share, provider: "door_cash")
    expect(refund.pass_night_shares).to eq(parent.id => share)
    expect(item.reload).to be_refunded
    expect(order).to be_partially_refunded
    expect(parent.reload).to be_issued
  end

  context "when the series turned pro-rated refunds off" do
    let!(:series) do
      create(:event_series, organization: org, name: "FD Alumni 2027", pass_night_refunds_enabled: false).tap do |series|
        EventSeriesMembership.create!(event_series: series, event: pass_event, role: :pass_sale, position: 0)
      end
    end

    it "cancels the night and voids its tickets without refunding, and the preview says so" do
      order = buy_pass
      shown = cancel_night(nights.first)
      expect(shown).to include("count" => 0, "total_cents" => 0)
      expect(shown.fetch("pass")).to include("refunds_enabled" => false, "withheld_holder_count" => 1,
        "withheld_ticket_count" => 1, "holder_count" => 0)

      expect(pass_refunds(order)).to be_empty
      expect(nights.first.event_cancellation_refund_run.pass_items).to be_empty
      expect(parent_of(order).child_tickets.find_by!(event: nights.first)).to be_cancelled
      expect(pass_tt.reload).to be_sales_paused
      expect(AuditLog.find_by!(action: "event.pass_night_refunds_prepared").metadata)
        .to include("holder_count" => 0, "withheld_holder_count" => 1)
    end

    it "is a finance setting the organizer can turn back on" do
      patch "/api/v1/organizer/event_series/#{series.id}", headers: owner_headers,
        params: { pass_night_refunds_enabled: true }
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body["pass_night_refunds_enabled"]).to be(true)
      expect(series.reload.pass_night_refunds_enabled).to be(true)
      expect(AuditLog.where(action: "event_series.updated", auditable: series).last.after_data)
        .to include("pass_night_refunds_enabled" => true)
    end
  end

  it "rejects a cancellation confirmed against a stale pass refund total" do
    buy_pass
    shown = preview(nights.first)
    buy_pass(email: "second@example.com")
    post "/api/v1/organizer/events/#{nights.first.id}/cancel", headers: owner_headers,
      params: { reason: "Gym closed", refund_count: shown["count"], refund_total_cents: shown["total_cents"] }
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body["error"]).to match(/Refund total changed/)
    expect(nights.first.reload).to be_published
  end

  it "lets the organizer resume pass sales after reviewing the price" do
    buy_pass
    cancel_night(nights.first)
    expect(pass_tt.reload).to be_sales_paused

    get "/api/v1/organizer/events/#{pass_event.id}/ticket_types/#{pass_tt.id}", headers: owner_headers
    expect(response.parsed_body["sales_pause_reason"]).to include("Night 1")

    post "/api/v1/organizer/events/#{pass_event.id}/ticket_types/#{pass_tt.id}/resume_sales", headers: owner_headers
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body).to include("sales_paused_at" => nil, "sales_pause_reason" => nil)
    expect(pass_tt.reload.on_sale?).to be(true)
    expect(AuditLog.where(action: "ticket_type.pass_sales_resumed", auditable: pass_tt).count).to eq(1)

    post "/api/v1/organizer/events/#{pass_event.id}/ticket_types/#{pass_tt.id}/resume_sales", headers: owner_headers
    expect(response).to have_http_status(:unprocessable_entity)
  end

  it "reduces the pass event's statement and the series report by the refunded share" do
    series = create(:event_series, organization: org, name: "FD Alumni 2027", revenue_share_bps: 1600)
    EventSeriesMembership.create!(event_series: series, event: pass_event, role: :pass_sale, position: 0)
    order = buy_pass
    before_payable = Settlements::Calculator.call(pass_event).attributes.fetch(:payable_cents)
    before_report = EventSeriesReport.call(series)

    cancel_night(nights.first)
    refund = pass_refunds(order).sole
    proceeds = refund.refund_items.sum(:organizer_proceeds_cents)
    expect(proceeds).to be_positive

    after_payable = Settlements::Calculator.call(pass_event).attributes.fetch(:payable_cents)
    expect(before_payable - after_payable).to eq(proceeds)
    after_report = EventSeriesReport.call(series)
    expect(after_report[:groups][:combined][:refund_cents] - before_report[:groups][:combined][:refund_cents])
      .to eq(refund.amount_cents)
    expect(after_report[:revenue_share][:share_cents]).to be < before_report[:revenue_share][:share_cents]
  end
end

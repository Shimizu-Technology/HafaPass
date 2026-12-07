# frozen_string_literal: true

require "rails_helper"
require "csv"
require "timeout"

RSpec.describe "Organizer partner sales report", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:profile) { create(:organizer_profile) }
  let(:organization) { profile.organization }
  let(:owner) { profile.user }
  let(:event) { create(:event, :published, organizer_profile: profile, timezone: "Pacific/Guam") }
  let(:general) { create(:ticket_type, event: event, name: "General", price_cents: 2500, quantity_available: 100) }
  let(:pass_type) { create(:ticket_type, event: event, name: "Weekend pass", price_cents: 6000, quantity_available: 20, is_pass: true) }
  let(:night_one) { create(:event, :published, organizer_profile: profile, title: "Night one") }
  let(:night_two) { create(:event, :published, organizer_profile: profile, title: "Night two") }
  let!(:alpha) { create(:promoter, event: event, name: "Alpha Bar", code: "ALPHA", category: "bar", commission_bps: 1000) }
  let!(:beta) { create(:promoter, event: event, name: "Beta Gym", code: "BETA", category: "gym", commission_bps: 0) }
  let!(:idle) { create(:promoter, event: event, name: "Idle Partner", code: "IDLE", active: false) }

  def utc(value)
    Time.utc(*value.split(/[-T:]/).map(&:to_i))
  end

  def live_payment(order, at:, amount: order.total_cents, provider: "stripe", environment: "live")
    create(:payment, :succeeded, order: order, amount_cents: amount, provider: provider, provider_environment: environment,
      succeeded_at: at)
  end

  def sale(promoter, status: :completed, completed_at:, subtotal:, fee: 0, **attributes)
    order = create(:order, event: event, status: status, completed_at: completed_at, subtotal_cents: subtotal,
      service_fee_cents: fee, total_cents: subtotal + fee, **attributes)
    ReferralAttribution.create!(order: order, promoter: promoter, code_snapshot: promoter.code, attributed_at: order.created_at)
    order
  end

  def line(order, type, quantity:, unit:, fee: 0)
    create(:order_item, order: order, ticket_type: type, quantity: quantity, unit_price_cents: unit, fee_cents: fee)
  end

  def ticket(order, item, status: :issued, type: item&.ticket_type, **attributes)
    create(:ticket, order: order, order_item: item, ticket_type: type, event: attributes.delete(:event) || event, status: status,
      **attributes)
  end

  def admit(ticket, reversed: false)
    action = AdmissionAction.create!(organization: organization, event: ticket.event, ticket: ticket, kind: :admit,
      result: :accepted, source: :manual, reason_code: "manual_admit", action_uuid: SecureRandom.uuid,
      occurred_at: utc("2026-12-05T10:00"), received_at: utc("2026-12-05T10:00"))
    return action unless reversed

    AdmissionAction.create!(organization: organization, event: ticket.event, ticket: ticket, kind: :reverse,
      result: :accepted, source: :manual, reason_code: "manual_reverse", action_uuid: SecureRandom.uuid,
      reverses_action: action, occurred_at: utc("2026-12-05T10:05"), received_at: utc("2026-12-05T10:05"))
  end

  def refund(order, cents, at:, status: :succeeded, payment: order.payments.first)
    create(:refund, order: order, payment: payment, amount_cents: cents, status: status, succeeded_at: status == :succeeded ? at : nil)
  end

  def dispute(order, cents, status:, payment: order.payments.first, **attributes)
    Dispute.create!(order: order, payment: payment, provider: "stripe", provider_dispute_id: "dp_#{SecureRandom.hex(6)}",
      amount_cents: cents, currency: "usd", status: status, opened_at: utc("2026-12-04T00:00"), **attributes)
  end

  def commission(order, promoter, kind, cents, refund: nil)
    PromoterCommissionEntry.create!(order: order, promoter: promoter, kind: kind, amount_cents: cents, currency: "usd",
      refund: refund, idempotency_key: "spec:#{SecureRandom.hex(6)}", occurred_at: utc("2026-12-05T00:00"))
  end

  # The reconciliation fixture. Dates are UTC; the event is in Pacific/Guam (UTC+10).
  let!(:fixture) do
    general
    # Repeated landings: visitor A on two local days (and again on the first),
    # visitor B once, beta's visitor once. A distribution landing never counts.
    [["visitor_partner_a_000001", "ALPHA", "2026-11-30T15:00"], ["visitor_partner_a_000001", "ALPHA", "2026-11-30T20:00"],
      ["visitor_partner_a_000001", "ALPHA", "2026-12-01T15:00"], ["visitor_partner_b_000001", "ALPHA", "2026-12-01T01:00"],
      ["visitor_partner_c_000001", "BETA", "2026-12-02T03:00"]].each do |visitor, code, at|
      PartnerLinks::RecordLanding.call(event_id: event.id, referral_code: code, anonymous_id: visitor, at: utc(at))
    end
    MarketplaceFunnelEvent.create!(event: event, promoter: alpha, stage: :event_view, visitor_hash: "view-only",
      occurred_at: utc("2026-12-01T00:00"))
    link = create(:distribution_link, event: event)
    MarketplaceFunnelEvent.create!(event: event, distribution_link: link, stage: :landing, visitor_hash: "distribution",
      occurred_at: utc("2026-12-01T00:00"))

    # A many-line live card sale with a pass: completed 15:30 UTC on Nov 30 is Dec 1 in Guam.
    multi = sale(alpha, completed_at: utc("2026-11-30T15:30"), subtotal: 11_000, fee: 550)
    payment = live_payment(multi, at: utc("2026-11-30T15:30"))
    direct_line = line(multi, general, quantity: 2, unit: 2500, fee: 250)
    pass_line = line(multi, pass_type, quantity: 1, unit: 6000, fee: 300)
    refunded_ticket = ticket(multi, direct_line, status: :cancelled)
    ticket(multi, direct_line, status: :checked_in, checked_in_at: utc("2026-12-05T10:00"), first_admitted_at: utc("2026-12-05T10:00"))
    pass_root = ticket(multi, pass_line)
    admit(ticket(multi, nil, type: pass_type, event: night_one, parent_ticket: pass_root))
    admit(ticket(multi, nil, type: pass_type, event: night_two, parent_ticket: pass_root), reversed: true)
    first_refund = refund(multi, 1000, at: utc("2026-12-02T20:00"))
    RefundTicket.create!(refund: first_refund, ticket: refunded_ticket, amount_cents: 1000)
    refund(multi, 500, at: utc("2026-12-04T00:00"))
    refund(multi, 700, at: nil, status: :failed)
    dispute(multi, 2000, status: :open)
    dispute(multi, 1500, status: :lost)
    commission(multi, alpha, :earned, 1050)
    commission(multi, alpha, :refund_reversal, -150, refund: first_refund)

    # A fulfilled free sale, later cancelled.
    free = sale(alpha, status: :cancelled, completed_at: utc("2026-12-01T02:00"), subtotal: 0, cancelled_at: utc("2026-12-03T00:00"))
    ticket(free, line(free, general, quantity: 1, unit: 0), status: :cancelled)

    # A door cash sale (no Stripe evidence) that was scanned in.
    cash = sale(alpha, completed_at: utc("2026-12-02T10:00"), subtotal: 2500, source: "box_office", payment_method: "door_cash")
    live_payment(cash, at: utc("2026-12-02T10:00"), provider: "cash", environment: nil)
    ticket(cash, line(cash, general, quantity: 1, unit: 2500), status: :checked_in, checked_in_at: utc("2026-12-05T11:00"))

    # A legacy paid sale without completed_at: its capture dates it (Nov 20 23:59 Guam).
    legacy = sale(alpha, completed_at: nil, subtotal: 3000, created_at: utc("2026-11-19T01:00"))
    live_payment(legacy, at: utc("2026-11-20T13:59"))
    ticket(legacy, line(legacy, general, quantity: 1, unit: 3000))
    dispute(legacy, 3000, status: :won)

    # Excluded: Stripe test mode in production, abandoned, expired and never fulfilled.
    test_card = sale(alpha, completed_at: utc("2026-12-01T03:00"), subtotal: 9900)
    live_payment(test_card, at: utc("2026-12-01T03:00"), environment: "test")
    ticket(test_card, line(test_card, general, quantity: 1, unit: 9900))
    refund(test_card, 900, at: utc("2026-12-02T00:00"))
    commission(test_card, alpha, :earned, 990)
    ticket(sale(alpha, status: :pending, completed_at: nil, subtotal: 8800), nil, type: general)
    sale(alpha, status: :expired, completed_at: nil, subtotal: 7700, expired_at: utc("2026-12-01T00:00"))
    # A late live capture on an expired order, classified never fulfilled and
    # then marked settled: still not a sale.
    never = sale(alpha, status: :expired, completed_at: nil, subtotal: 6600)
    late = live_payment(never, at: utc("2026-12-01T00:00"))
    UnfulfilledCapture.create!(order: never, payment: late, capture_scope: "order",
      code: "late_payment_success_after_hold_expiry", captured_cents: 6600, currency: "usd", proceeds_cents: 6600, fee_cents: 0,
      organizer_fee_cents: 0, tax_cents: 0, processing_bearer: "platform", dispute_fee_bearer: "platform",
      allocation_policy: "item_record", policy_version: "nfc-v2.1", provenance: "lifecycle")
    never.update!(status: :partially_refunded)
    expect(never.reload).to be_never_fulfilled

    # Beta: one live card sale with a late-won dispute.
    beta_sale = sale(beta, completed_at: utc("2026-12-02T13:30"), subtotal: 2500, fee: 125)
    beta_payment = live_payment(beta_sale, at: utc("2026-12-02T13:30"))
    ticket(beta_sale, line(beta_sale, general, quantity: 1, unit: 2500, fee: 125))
    dispute(beta_sale, 2625, status: :lost, payment: beta_payment).update!(loss_reversed_at: Time.current)

    # Unrelated distribution attribution stays out of the partner report.
    distributed = create(:order, event: event, completed_at: utc("2026-12-01T05:00"), subtotal_cents: 4000, service_fee_cents: 0,
      total_cents: 4000)
    live_payment(distributed, at: utc("2026-12-01T05:00"))
    AcquisitionAttribution.create!(order: distributed, distribution_link: link, visitor_hash: "distribution",
      attributed_at: distributed.created_at)

    { multi: multi, payment: payment }
  end

  # Production finance leaves Stripe test-mode sales out (Order.excluding_test_payments).
  before { allow(Rails.env).to receive(:production?).and_return(true) }

  def member(role)
    create(:organization_membership, organization: organization, user: create(:user), role: role).user
  end

  def headers_for(user)
    auth_headers(user).merge("X-Organization-Id" => organization.id.to_s)
  end

  def report_json(user = owner)
    get "/api/v1/organizer/events/#{event.id}/partner_sales_report", headers: headers_for(user)
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body
  end

  def report_csv(user = owner)
    get "/api/v1/organizer/events/#{event.id}/partner_sales_report/export", headers: headers_for(user)
    expect(response).to have_http_status(:ok), response.body
    CSV.parse(response.body.delete_prefix("﻿"), headers: true)
  end

  def cents(value)
    (BigDecimal(value) * 100).to_i
  end

  it "reconciles each fact on its own grain with event-local dates" do
    body = report_json

    expect(body["event"]).to include("id" => event.id, "timezone" => "Pacific/Guam")
    rows = body["partners"].index_by { |row| row["code"] }
    expect(rows.keys).to eq(%w[ALPHA BETA IDLE])
    expect(rows["ALPHA"]).to include(
      "visits" => 3, "sales" => 4, "gross_charged_cents" => 17_050, "refunds" => 2, "refunded_cents" => 1500,
      "net_charged_cents" => 15_550, "units_sold" => 6, "units_returned" => 2, "net_units" => 4,
      "admission_credentials" => 7, "admitted" => 3,
      "disputes" => {
        "open" => { "count" => 1, "amount_cents" => 2000 }, "won" => { "count" => 1, "amount_cents" => 3000 },
        "lost" => { "count" => 1, "amount_cents" => 1500 }, "late_win" => { "count" => 0, "amount_cents" => 0 }
      },
      "commission" => { "earned_cents" => 1050, "refund_reversed_cents" => 150, "dispute_reversed_cents" => 0,
        "credited_cents" => 0, "net_reversed_cents" => 150, "booked_cents" => 900, "paid_out_cents" => 0,
        "open_review_cents" => 0 }
    )
    expect(rows["BETA"]).to include(
      "visits" => 1, "sales" => 1, "gross_charged_cents" => 2625, "refunds" => 0, "net_charged_cents" => 2625,
      "units_sold" => 1, "net_units" => 1, "admission_credentials" => 1, "admitted" => 0,
      "commission" => { "earned_cents" => 0, "refund_reversed_cents" => 0, "dispute_reversed_cents" => 0,
        "credited_cents" => 0, "net_reversed_cents" => 0, "booked_cents" => 0, "paid_out_cents" => 0,
        "open_review_cents" => 0 }
    )
    expect(rows["BETA"]["disputes"]["late_win"]).to eq("count" => 1, "amount_cents" => 2625)
    expect(rows["IDLE"]).to include("visits" => 0, "sales" => 0, "gross_charged_cents" => 0, "active" => false)
    expect(body["totals"]).to include("visits" => 4, "sales" => 5, "gross_charged_cents" => 19_675, "refunded_cents" => 1500,
      "net_charged_cents" => 18_175, "units_sold" => 7, "net_units" => 5, "admission_credentials" => 8, "admitted" => 3)
    expect(body["totals"]["commission"]).to include("booked_cents" => 900)

    expect(body["visits_by_date"]).to eq([
      { "partner_id" => alpha.id, "date" => "2026-12-01", "visits" => 2 },
      { "partner_id" => alpha.id, "date" => "2026-12-02", "visits" => 1 },
      { "partner_id" => beta.id, "date" => "2026-12-02", "visits" => 1 }
    ])
    expect(body["sales_by_completion_date"]).to eq([
      { "partner_id" => alpha.id, "date" => "2026-11-20", "sales" => 1, "gross_charged_cents" => 3000 },
      { "partner_id" => alpha.id, "date" => "2026-12-01", "sales" => 2, "gross_charged_cents" => 11_550 },
      { "partner_id" => alpha.id, "date" => "2026-12-02", "sales" => 1, "gross_charged_cents" => 2500 },
      { "partner_id" => beta.id, "date" => "2026-12-02", "sales" => 1, "gross_charged_cents" => 2625 }
    ])
    expect(body["refunds_by_refund_date"]).to eq([
      { "partner_id" => alpha.id, "date" => "2026-12-03", "refunds" => 1, "refunded_cents" => 1000 },
      { "partner_id" => alpha.id, "date" => "2026-12-04", "refunds" => 1, "refunded_cents" => 500 }
    ])
  end

  it "keeps Stripe test-mode sales outside production, like the other finance reports" do
    allow(Rails.env).to receive(:production?).and_return(false)
    alpha_row = report_json["partners"].find { |row| row["code"] == "ALPHA" }

    expect(alpha_row).to include("sales" => 5, "gross_charged_cents" => 26_950, "refunds" => 3, "refunded_cents" => 2400)
    expect(alpha_row["commission"]).to include("earned_cents" => 2040, "booked_cents" => 1890)
  end

  it "leaves refunds and disputes the sale does not own, or that wait on a hold, out of the report and CSV" do
    baseline = report_json["partners"].find { |row| row["code"] == "BETA" }

    # A legacy sale with two live captures: neither payment positively owns it.
    dual = sale(beta, completed_at: utc("2026-12-02T14:00"), subtotal: 2000)
    first = live_payment(dual, at: utc("2026-12-02T14:00"))
    second = live_payment(dual, at: utc("2026-12-02T14:05"))
    ticket(dual, line(dual, general, quantity: 1, unit: 2000))
    refund(dual, 2000, at: utc("2026-12-03T00:00"), payment: second)
    dispute(dual, 2000, status: :lost, payment: second)
    dispute(dual, 2000, status: :open, payment: first)
    # A single-capture sale whose refund and dispute still wait on a sale-effect hold.
    held = sale(beta, completed_at: utc("2026-12-02T15:00"), subtotal: 1500)
    live_payment(held, at: utc("2026-12-02T15:00"))
    ticket(held, line(held, general, quantity: 1, unit: 1500))
    Commerce::SaleEffectHold.hold!(refund(held, 500, at: utc("2026-12-03T01:00")), reason: "spec_unproven_owner")
    Commerce::SaleEffectHold.hold!(dispute(held, 1500, status: :open), reason: "spec_unproven_owner")

    row = report_json["partners"].find { |item| item["code"] == "BETA" }
    expect(row).to include("sales" => 3, "gross_charged_cents" => 6125, "refunds" => 0, "refunded_cents" => 0,
      "net_charged_cents" => 6125, "units_sold" => 3, "units_returned" => 0)
    expect(row["disputes"]).to eq(baseline["disputes"])
    expect(response.parsed_body["refunds_by_refund_date"].map { |item| item["partner_id"] }).not_to include(beta.id)
    total = report_csv.find { |item| item["Row"] == "Partner total" && item["Code"] == "BETA" }
    expect(total.to_h.values_at("Refunds", "Refunded", "Open disputes", "Lost disputes", "Late win disputes"))
      .to eq(%w[0 0.00 0 0 1])
  end

  it "counts only live refunds and disputes on a legacy order paid in both modes" do
    baseline = report_json["partners"].find { |row| row["code"] == "BETA" }
    mixed = sale(beta, completed_at: utc("2026-12-02T16:00"), subtotal: 5250)
    live = live_payment(mixed, at: utc("2026-12-02T16:00"))
    test_capture = live_payment(mixed, at: utc("2026-12-02T16:10"), amount: 500, environment: "test")
    ticket(mixed, line(mixed, general, quantity: 1, unit: 5250))
    refund(mixed, 500, at: utc("2026-12-03T02:00"), payment: test_capture)
    refund(mixed, 5250, at: utc("2026-12-03T03:00"), payment: live)
    dispute(mixed, 500, status: :lost, payment: test_capture)
    dispute(mixed, 5250, status: :open, payment: live)

    body = report_json
    row = body["partners"].find { |item| item["code"] == "BETA" }
    expect(row).to include("sales" => 2, "gross_charged_cents" => 7875, "refunds" => 1, "refunded_cents" => 5250,
      "net_charged_cents" => 2625)
    expect(row["disputes"]).to eq(baseline["disputes"].merge("open" => { "count" => 1, "amount_cents" => 5250 }))
    expect(body["refunds_by_refund_date"].select { |item| item["partner_id"] == beta.id })
      .to eq([{ "partner_id" => beta.id, "date" => "2026-12-03", "refunds" => 1, "refunded_cents" => 5250 }])
    total = report_csv.find { |item| item["Row"] == "Partner total" && item["Code"] == "BETA" }
    expect(total.to_h.values_at("Refunds", "Refunded", "Net charged", "Open disputes", "Lost disputes"))
      .to eq(%w[1 52.50 26.25 1 0])
  end

  it "dates a legacy live sale by its live capture, not an earlier test capture" do
    legacy_mixed = sale(beta, completed_at: nil, subtotal: 4000, created_at: utc("2026-12-04T00:00"))
    live_payment(legacy_mixed, at: utc("2026-12-04T16:00"), amount: 4000, environment: "test")
    live_payment(legacy_mixed, at: utc("2026-12-05T16:00"))

    body = report_json
    expect(body["sales_by_completion_date"].select { |item| item["partner_id"] == beta.id }).to eq([
      { "partner_id" => beta.id, "date" => "2026-12-02", "sales" => 1, "gross_charged_cents" => 2625 },
      { "partner_id" => beta.id, "date" => "2026-12-06", "sales" => 1, "gross_charged_cents" => 4000 }
    ])
    dated = report_csv.select { |item| item["Row"] == "Completion date" && item["Code"] == "BETA" }
    expect(dated.map { |item| item.to_h.values_at("Date (Pacific/Guam)", "Sales", "Gross charged") })
      .to eq([%w[2026-12-02 1 26.25], %w[2026-12-06 1 40.00]])
  end

  it "dates a legacy sale without completed_at by its recorded fulfilling payment first" do
    legacy_fulfilled = sale(beta, completed_at: nil, subtotal: 3500, created_at: utc("2026-12-04T00:00"))
    live_payment(legacy_fulfilled, at: utc("2026-12-04T16:00"))
    fulfilling = live_payment(legacy_fulfilled, at: utc("2026-12-06T16:00"))
    legacy_fulfilled.update!(fulfilled_by_payment_id: fulfilling.id)

    expect(report_json["sales_by_completion_date"].select { |item| item["partner_id"] == beta.id }.pluck("date", "gross_charged_cents"))
      .to eq([["2026-12-02", 2625], ["2026-12-07", 3500]])
  end

  it "skips a test-mode fulfilling payment when dating a legacy live sale in production" do
    legacy_test_fulfilled = sale(beta, completed_at: nil, subtotal: 3500, created_at: utc("2026-12-04T00:00"))
    test_capture = live_payment(legacy_test_fulfilled, at: utc("2026-12-04T16:00"), environment: "test")
    live_payment(legacy_test_fulfilled, at: utc("2026-12-06T16:00"))
    legacy_test_fulfilled.update!(fulfilled_by_payment_id: test_capture.id)

    expect(report_json["sales_by_completion_date"].select { |item| item["partner_id"] == beta.id }.pluck("date", "gross_charged_cents"))
      .to eq([["2026-12-02", 2625], ["2026-12-07", 3500]])
  end

  it "leaves a legacy never-fulfilled order out before it is classified" do
    legacy_late = sale(alpha, status: :refunded, completed_at: nil, subtotal: 5000)
    capture = live_payment(legacy_late, at: utc("2026-12-01T06:00"))
    ReconciliationException.create!(order: legacy_late, payment: capture, code: "late_payment_success_after_hold_expiry",
      actual_amount_cents: 5000, actual_currency: "usd")
    refund(legacy_late, 5000, at: utc("2026-12-01T07:00"), payment: capture)
    expect(legacy_late.reload.never_fulfilled_at).to be_nil

    row = report_json["partners"].find { |item| item["code"] == "ALPHA" }
    expect(row).to include("sales" => 4, "gross_charged_cents" => 17_050, "refunds" => 2, "refunded_cents" => 1500)
    expect(response.parsed_body["sales_by_completion_date"].sum { |item| item["sales"] }).to eq(5)
  end

  it "keeps partner commission payouts out of the booked balance everywhere" do
    commission(fixture[:multi], alpha, :payout, -200)

    body = report_json
    expect(body["partners"].first["commission"]).to eq("earned_cents" => 1050,
      "refund_reversed_cents" => 150, "dispute_reversed_cents" => 0, "credited_cents" => 0,
      "net_reversed_cents" => 150, "booked_cents" => 900, "paid_out_cents" => 200, "open_review_cents" => 0)
    total = report_csv.find { |row| row["Row"] == "Partner total" && row["Code"] == "ALPHA" }
    expect(total.to_h.values_at("Booked commission (earned less net reversed)", "Commission paid out (separate)")).to eq(%w[9.00 2.00])
    get "/api/v1/organizer/events/#{event.id}/promoters", headers: headers_for(owner)
    expect(response.parsed_body["promoters"].find { |item| item["code"] == "ALPHA" }).to include("net_commission_cents" => 900)
  end

  it "neutralizes spreadsheet formulas in partner names and codes" do
    names = { "=SUM(1+1)" => "EQ", "+1 Club" => "PLUS", "-Minus Lounge" => "-DASH", "@Handle Gym" => "AT" }
    names.each { |name, code| create(:promoter, event: event, name: name, code: code) }

    rows = report_csv.select { |row| row["Row"] == "Partner total" }.index_by { |row| row["Partner"] }
    names.each_key { |name| expect(rows).to have_key("\t#{name}") }
    expect(rows["\t-Minus Lounge"]["Code"]).to eq("\t-DASH")
    expect(rows["\tAlpha Bar"]).to be_nil
  end

  it "exports a CSV with exactly the report's quantities and cents" do
    # Both requests stamp calculated_at; freeze time so they share one second.
    body, csv = freeze_time { [report_json, report_csv] }
    expect(response.headers["Content-Disposition"]).to include("#{event.slug}-partner-sales.csv")
    expect(csv.headers).to include("Date (Pacific/Guam)", "Late win disputes",
      "Booked commission (earned less net reversed)",
      "Commission paid out (separate)", "Calculated at (Pacific/Guam)")
    expect(body["calculated_at"]).to end_with("+10:00")
    expect(body["commission_base"]).to include("refund and dispute reversals", "Payouts are shown separately")
    expect(csv.map { |row| row["Calculated at (Pacific/Guam)"] }.uniq).to eq([body["calculated_at"]])

    totals = csv.select { |row| row["Row"] == "Partner total" }
    expect(totals.map { |row| row["Code"] }).to eq(%w[ALPHA BETA IDLE])
    [*body["partners"].zip(totals), [body["totals"], csv.find { |row| row["Row"] == "All partners" }]].each do |json, row|
      expect([row["Visits"], row["Sales"], row["Refunds"], row["Units sold"], row["Units refunded or cancelled"], row["Net units"],
        row["Admission credentials"], row["Admitted"]]).to eq(json.values_at("visits", "sales", "refunds",
          "units_sold", "units_returned", "net_units", "admission_credentials", "admitted").map(&:to_s))
      expect([row["Gross charged"], row["Refunded"], row["Net charged"]].map { |value| cents(value) })
        .to eq(json.values_at("gross_charged_cents", "refunded_cents", "net_charged_cents"))
      %w[open won lost late_win].each do |bucket|
        label = bucket.humanize
        expect([row["#{label} disputes"], cents(row["#{label} dispute amount"])])
          .to eq([json["disputes"][bucket]["count"].to_s, json["disputes"][bucket]["amount_cents"]])
      end
      expect([row["Commission earned"], row["Commission refund reversed"], row["Commission dispute reversed"],
        row["Commission credits (approved)"], row["Commission net reversed (refund + dispute - credits)"],
        row["Booked commission (earned less net reversed)"], row["Commission paid out (separate)"],
        row["Commission open review"]]
        .map { |value| cents(value) }).to eq(json["commission"].values_at("earned_cents",
          "refund_reversed_cents", "dispute_reversed_cents", "credited_cents",
          "net_reversed_cents", "booked_cents", "paid_out_cents", "open_review_cents"))
    end

    codes = body["partners"].to_h { |row| [row["partner_id"], row["code"]] }
    dated = ->(label) { csv.select { |row| row["Row"] == label } }
    expect(dated.call("Visit date").map { |row| [row["Code"], row["Date (Pacific/Guam)"], row["Visits"]] })
      .to eq(body["visits_by_date"].map { |row| [codes[row["partner_id"]], row["date"], row["visits"].to_s] })
    expect(dated.call("Completion date").map { |row| [row["Code"], row["Date (Pacific/Guam)"], row["Sales"], cents(row["Gross charged"])] })
      .to eq(body["sales_by_completion_date"].map { |row| [codes[row["partner_id"]], row["date"], row["sales"].to_s, row["gross_charged_cents"]] })
    expect(dated.call("Refund date").map { |row| [row["Code"], row["Date (Pacific/Guam)"], row["Refunds"], cents(row["Refunded"])] })
      .to eq(body["refunds_by_refund_date"].map { |row| [codes[row["partner_id"]], row["date"], row["refunds"].to_s, row["refunded_cents"]] })
    expect(AuditLog.where(action: "sales.exported", auditable: event).last.metadata).to include("view" => "partner_sales")
  end

  it "shows the report's booked commission on the partner list for finance-capable staff" do
    get "/api/v1/organizer/events/#{event.id}/promoters", headers: headers_for(owner)
    row = response.parsed_body["promoters"].find { |item| item["code"] == "ALPHA" }

    expect(row).to include("earned_cents" => 1050, "reversed_cents" => 150,
      "refund_reversed_cents" => 150, "dispute_reversed_cents" => 0, "credited_cents" => 0,
      "net_reversed_cents" => 150, "net_commission_cents" => 900, "open_review_cents" => 0,
      "attributed_orders" => 8)
  end

  describe "role matrix" do
    let(:finance) { member(:finance) }
    let(:marketer) { member(:marketer) }
    let(:manager) { member(:manager) }
    let(:scanner) { member(:scanner) }
    let(:outsider) { create(:user) }
    let(:report_path) { "/api/v1/organizer/events/#{event.id}/partner_sales_report" }
    let(:promoters_path) { "/api/v1/organizer/events/#{event.id}/promoters" }

    before { allow(ClerkIdentity).to receive(:verified_email_addresses).and_return([]) }

    it "opens the report and CSV to owner, manager and finance-only staff with identical totals" do
      expected = report_json(owner)["partners"]
      [manager, finance].each do |user|
        expect(report_json(user)["partners"]).to eq(expected)
        csv = report_csv(user)
        expect(csv.select { |row| row["Row"] == "Partner total" }.map { |row| cents(row["Gross charged"]) })
          .to eq(expected.map { |row| row["gross_charged_cents"] })
      end
    end

    it "refuses partner money to marketing-only, scanner and unaffiliated users" do
      [marketer, scanner, outsider].each do |user|
        get report_path, headers: headers_for(user)
        expect(response).to have_http_status(:forbidden)
        expect(response.body).not_to include("gross_charged_cents")
        get "#{report_path}/export", headers: headers_for(user)
        expect(response).to have_http_status(:forbidden)
        expect(response.body).not_to include("Gross charged")
      end
    end

    it "keeps partner setup for marketing-only staff without any money field" do
      get promoters_path, headers: headers_for(marketer)
      expect(response).to have_http_status(:ok)
      rows = response.parsed_body["promoters"]
      expect(rows.map { |row| row["code"] }).to eq(%w[ALPHA BETA IDLE])
      rows.each { |row| expect(row.keys).not_to include("earned_cents", "reversed_cents", "net_commission_cents") }
      expect(response.body).not_to match(/_cents"/)

      post promoters_path, params: { name: "New Partner", code: "NEWONE" }, headers: headers_for(marketer), as: :json
      expect(response).to have_http_status(:created)
      expect(response.parsed_body.keys).not_to include("earned_cents", "net_commission_cents")
      patch "#{promoters_path}/#{alpha.id}", params: { commission_bps: 500 }, headers: headers_for(marketer), as: :json
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.keys).not_to include("earned_cents", "net_commission_cents")
    end

    it "includes money on partner setup for owner and manager, and keeps setup closed to finance-only staff" do
      [owner, manager].each do |user|
        get promoters_path, headers: headers_for(user)
        expect(response.parsed_body["promoters"].first.keys).to include("earned_cents", "reversed_cents", "net_commission_cents")
      end
      get promoters_path, headers: headers_for(finance)
      expect(response).to have_http_status(:forbidden)
    end

    it "grants the report to an event-scoped manager assignment on a marketing membership" do
      user = member(:marketer)
      create(:event_staff_assignment, event: event, user: user, role: :manager)

      expect(report_json(user)["totals"]["gross_charged_cents"]).to eq(19_675)
      other = create(:event, :published, organizer_profile: profile)
      get "/api/v1/organizer/events/#{other.id}/partner_sales_report", headers: headers_for(user)
      expect(response).to have_http_status(:forbidden)
    end
  end
end

# One read-only REPEATABLE READ snapshot per report, so a sale committed on
# another connection mid-report cannot appear in units but not in sales.
RSpec.describe PartnerLinks::ReportService, "snapshot isolation" do
  self.use_transactional_tests = false

  let(:profile) { create(:organizer_profile) }
  let(:event) { create(:event, :published, organizer_profile: profile, timezone: "Pacific/Guam") }
  let!(:general) { create(:ticket_type, event: event, price_cents: 2500, quantity_available: 10) }
  let!(:partner) { create(:promoter, event: event, code: "SNAP", commission_bps: 0) }

  # Committed rows include append-only audit logs, which cannot be deleted
  # row by row and restrict their organization, so clean up with the
  # guarded truncate that spec/support/non_transactional_cleanup.rb also runs.
  after do
    raise "Test database required" unless Rails.env.test? &&
      ActiveRecord::Base.connection.select_value("SELECT current_database()").end_with?("_test")

    NonTransactionalCleanup.truncate_all!
  end

  def settings
    ActiveRecord::Base.connection.select_rows(
      "SELECT current_setting('transaction_isolation'), current_setting('transaction_read_only')"
    ).first
  end

  it "reads every fact from one read-only REPEATABLE READ snapshot when no transaction is open" do
    report = described_class.new(event: event)
    observed = []
    allow(report).to receive(:refunds_by_date).and_wrap_original do |method|
      next method.call if observed.any?

      observed << settings
      # A sale commits on another connection after sales were read but before units.
      worker = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          order = create(:order, event: event, completed_at: Time.current, subtotal_cents: 2500, service_fee_cents: 0, total_cents: 2500)
          ReferralAttribution.create!(order: order, promoter: partner, code_snapshot: partner.code, attributed_at: Time.current)
          item = create(:order_item, order: order, ticket_type: general, unit_price_cents: 2500, fee_cents: 0)
          create(:ticket, order: order, order_item: item, ticket_type: general, event: event)
        end
      end
      # value re-raises anything the writer thread raised.
      Timeout.timeout(10) { worker.value }
      method.call
    end

    expect(ActiveRecord::Base.connection.open_transactions).to eq(0)
    row = report.report[:partners].first
    expect(observed).to eq([["repeatable read", "on"]])
    expect(row.values_at(:sales, :units_sold)).to eq([0, 0])
    expect(described_class.new(event: event).report[:partners].first.values_at(:sales, :units_sold)).to eq([1, 1])
  end

  it "loads partners for the CSV inside the same snapshot" do
    report = described_class.new(event: event)
    observed = []
    allow(report).to receive(:partners).and_wrap_original do |method|
      observed << settings if observed.empty?
      method.call
    end

    expect(ActiveRecord::Base.connection.open_transactions).to eq(0)
    _header, rows = report.csv
    expect(observed).to eq([["repeatable read", "on"]])
    expect(rows.first.values_at(0, 2)).to eq(["Partner total", "SNAP"])
  end

  it "inherits the caller's transaction instead of opening its own" do
    report = described_class.new(event: event)
    observed = []
    allow(report).to receive(:refunds_by_date).and_wrap_original do |method|
      observed << settings if observed.empty?
      method.call
    end

    ActiveRecord::Base.transaction { report.report }
    expect(observed).to eq([["read committed", "off"]])
  end
end

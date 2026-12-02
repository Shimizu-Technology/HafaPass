# frozen_string_literal: true

require "rails_helper"
require "csv"

RSpec.describe "Admin monthly CPA custodial & BPT export", type: :request do
  include ActiveSupport::Testing::TimeHelpers
  let(:admin) { create(:user, :admin) }
  let(:export_path) { "/api/v1/admin/tax_reports/cpa_monthly_export" }
  let(:json_path) { "/api/v1/admin/tax_reports/cpa_monthly" }

  # Pacific/Guam is UTC+10 year-round (no DST):
  # 2026-09-30 13:59:59 UTC == 2026-09-30 23:59:59 ChST (September)
  # 2026-09-30 14:00:00 UTC == 2026-10-01 00:00:00 ChST (October)
  # 2026-10-31 14:00:00 UTC == 2026-11-01 00:00:00 ChST (November)
  let(:october_start_utc) { Time.utc(2026, 9, 30, 14, 0, 0) }
  let(:november_start_utc) { Time.utc(2026, 10, 31, 14, 0, 0) }

  def captured_order(event:, at:, subtotal:, fee:, discount: 0, organizer_fee: 0, processing_bearer: "platform",
    environment: "live", provider: "stripe", currency: "usd", payment_id: nil, payment_method: "stripe",
    buyer_email: "private-buyer@example.invalid")
    buyer_fee = fee - organizer_fee
    order = create(:order, :completed,
      event: event,
      completed_at: at,
      currency: currency,
      payment_method: payment_method,
      buyer_name: "Private Buyer Name",
      buyer_email: buyer_email,
      subtotal_cents: subtotal,
      discount_cents: discount,
      service_fee_cents: buyer_fee,
      organizer_fee_cents: organizer_fee,
      total_cents: subtotal - discount + buyer_fee,
      processing_fee_bearer_snapshot: processing_bearer)
    item = create(:order_item,
      order: order,
      quantity: 1,
      unit_price_cents: subtotal,
      subtotal_cents: subtotal,
      discount_cents: discount,
      fee_cents: buyer_fee,
      organizer_fee_cents: organizer_fee,
      organizer_proceeds_cents: subtotal - discount - organizer_fee)
    payment = create(:payment, :succeeded,
      order: order,
      provider: provider,
      provider_environment: environment,
      amount_cents: order.total_cents,
      currency: currency,
      created_at: at,
      **(payment_id ? { provider_payment_id: payment_id } : {}))
    create(:fee_component, order: order, kind: "platform", estimated: false, amount_cents: fee, created_at: at) if fee.positive?
    [order, item, payment]
  end

  def settlement_unpaid_balance_cents(calc_attrs)
    if calc_attrs[:negative_balance_cents].positive?
      -calc_attrs[:negative_balance_cents]
    else
      calc_attrs[:payable_cents] - calc_attrs[:paid_cents]
    end
  end

  def fetch_csv(year:, month:)
    get export_path, params: { year: year, month: month }, headers: auth_headers(admin)
    expect(response).to have_http_status(:ok)
    CSV.parse(response.body, headers: true)
  end

  it "separates custodial liability from fee revenue, marks W-9 nonprofit separately from DRT verification, crosses months cleanly, and reconciles with Settlements::Calculator" do
    org = create(:organization, name: "Secret Legal Org")
    create(:organizer_tax_information, organization: org, tax_classification: "nonprofit",
      legal_name: "Secret Nonprofit Legal Name", tin: "123456789")
    event = create(:event, organization: org, title: "Private Gala Title")

    order, item, capture = captured_order(
      event: event, at: october_start_utc, subtotal: 10_000, fee: 600, processing_bearer: "platform"
    )
    create(:fee_component, order: order, kind: "processing", estimated: false, amount_cents: 320,
      created_at: october_start_utc + 1.hour)
    create(:fee_component, order: order, kind: "processing", estimated: true, amount_cents: 999,
      created_at: october_start_utc + 1.hour)

    BalanceAdjustment.create!(
      organization: org, event: event, kind: "reserve_hold", amount_cents: -1_000, currency: "usd",
      status: :posted, reason: "10% 30-day chargeback reserve",
      created_at: october_start_utc + 5.days, effective_at: october_start_utc + 5.days
    )
    settlement = create(:settlement, event: event, organization: org)
    account = create(:connected_account, organization: org, provider: "manual", with_readiness_approval: false)
    create(:payout,
      connected_account: account, settlement: settlement, event: event, organization: org,
      provider: "manual", status: :paid, paid_at: october_start_utc + 6.days,
      amount_cents: 9_000, withheld_cents: 0, carried_withholding_cents: 0)

    refund = create(:refund, order: order, payment: capture, succeeded_at: november_start_utc, amount_cents: 350)
    create(:refund_item, refund: refund, order_item: item,
      amount_cents: 350, organizer_proceeds_cents: 300, fee_cents: 50, organizer_fee_cents: 0)
    Dispute.create!(
      order: order, payment: capture, provider: "stripe", provider_dispute_id: "dp_lost_1",
      amount_cents: 200, currency: "usd", status: :lost,
      opened_at: november_start_utc + 1.day, closed_at: november_start_utc + 2.days
    )
    BalanceAdjustment.create!(
      organization: org, event: event, kind: "reserve_release", amount_cents: 1_000, currency: "usd",
      status: :posted, reason: "30-day reserve released",
      created_at: november_start_utc + 10.days, effective_at: november_start_utc + 10.days
    )
    create(:payout,
      connected_account: account, settlement: settlement, event: event, organization: org,
      provider: "manual", status: :paid, paid_at: november_start_utc + 11.days,
      amount_cents: 500, withheld_cents: 120, carried_withholding_cents: 0)

    oct = fetch_csv(year: 2026, month: 10)
    expect(response.headers["Cache-Control"]).to include("no-store")
    expect(response.headers["Content-Disposition"]).to include("hafapass-cpa-monthly-2026-10.csv")
    expect(response.body).not_to include(
      "Secret Legal Org", "Secret Nonprofit Legal Name", "Private Gala Title",
      "Private Buyer Name", "private-buyer@example.invalid", "123456789"
    )

    expect(oct.size).to eq(2)
    oct_event = oct[0].to_h
    oct_total = oct[1].to_h
    expect(oct_event).to eq({
      "row_type" => "event",
      "month" => "2026-10",
      "organization_id" => org.id.to_s,
      "event_id" => event.id.to_s,
      "w9_nonprofit_classification" => "yes",
      "drt_exemption_verified" => "not_tracked",
      "nonprofit_exemption_note" => CpaMonthlyReport::NONPROFIT_NOTE,
      "opening_custodial_liability" => "0.00",
      "proceeds_collected" => "100.00",
      "proceeds_refunded" => "0.00",
      "chargebacks" => "0.00",
      "organizer_processing_deducted" => "0.00",
      "other_adjustments" => "0.00",
      "organizer_payouts_made" => "90.00",
      "payout_reversals" => "0.00",
      "closing_custodial_liability" => "10.00",
      "closing_custodial_payables" => "10.00",
      "closing_organizer_deficits" => "0.00",
      "opening_buyer_refunds_owed" => "0.00",
      "buyer_refund_captures" => "0.00",
      "buyer_refunds_paid" => "0.00",
      "closing_buyer_refunds_owed" => "0.00",
      "reserve_held" => "10.00",
      "reserve_released" => "0.00",
      "ending_reserve_balance" => "10.00",
      "unallocated_refunds_exception" => "0.00",
      "cumulative_unallocated_refunds_exception" => "0.00",
      "reconciliation_exception_flag" => "no",
      "reconciliation_exception_note" => "",
      "prior_period_note" => "",
      "non_custodial_settlement_bridge" => "0.00",
      "backup_withholding_memo" => "0.00",
      "fee_revenue_gross" => "6.00",
      "fee_refunds" => "0.00",
      "fee_revenue_net" => "6.00",
      "stripe_processing_costs_informational" => "3.20",
      "bpt_base_fee_revenue_estimate" => "6.00",
      "estimated_bpt_rate_pct" => "4.00",
      "estimated_bpt_on_fee_revenue_estimate" => "0.24",
      "currency" => "USD"
    })
    expect(oct_total).to include(
      "row_type" => "total",
      "organization_id" => "",
      "event_id" => "",
      "w9_nonprofit_classification" => "",
      "drt_exemption_verified" => "not_tracked",
      "nonprofit_exemption_note" => "1 W-9 nonprofit row(s) (current at export time); DRT exemption not tracked",
      "closing_custodial_liability" => "10.00",
      "closing_custodial_payables" => "10.00",
      "closing_organizer_deficits" => "0.00",
      "ending_reserve_balance" => "10.00",
      "fee_revenue_net" => "6.00",
      "estimated_bpt_on_fee_revenue_estimate" => "0.24"
    )

    nov = fetch_csv(year: 2026, month: 11)
    expect(nov.size).to eq(2)
    nov_event = nov[0].to_h
    expect(nov_event).to include(
      "opening_custodial_liability" => "10.00",
      "proceeds_collected" => "0.00",
      "proceeds_refunded" => "3.00",
      "chargebacks" => "2.00",
      "organizer_payouts_made" => "5.00",
      "payout_reversals" => "0.00",
      "closing_custodial_liability" => "0.00",
      "reserve_released" => "10.00",
      "ending_reserve_balance" => "0.00",
      "backup_withholding_memo" => "1.20",
      "fee_refunds" => "0.50",
      "fee_revenue_net" => "-0.50",
      "estimated_bpt_on_fee_revenue_estimate" => "0.00"
    )

    expect(nov_event["opening_custodial_liability"]).to eq(oct_event["closing_custodial_liability"])

    settlement_calc = Settlements::Calculator.call(event).attributes
    nov_report = CpaMonthlyReport.new(2026, 11).report[:rows].first
    oct_report = CpaMonthlyReport.new(2026, 10).report[:rows].first

    unrestricted_closing = nov_report[:closing_custodial_liability_cents] -
      nov_report[:ending_reserve_balance_cents] +
      nov_report[:non_custodial_settlement_bridge_cents]
    expect(unrestricted_closing).to eq(settlement_unpaid_balance_cents(settlement_calc))
    expect(nov_report[:ending_reserve_balance_cents]).to eq(settlement_calc[:reserve_cents])
    expect(oct_report[:fee_revenue_net_cents] + nov_report[:fee_revenue_net_cents]).to eq(settlement_calc[:platform_fee_cents])
    expect(oct_report[:stripe_processing_costs_cents] + nov_report[:stripe_processing_costs_cents])
      .to eq(settlement_calc[:processing_fee_cents] + settlement_calc[:platform_processing_fee_cents])

    dec = fetch_csv(year: 2026, month: 12)
    expect(dec.size).to eq(1)
    expect(dec.first.to_h).to include(
      "row_type" => "total",
      "month" => "2026-12",
      "opening_custodial_liability" => "0.00",
      "closing_custodial_liability" => "0.00",
      "closing_custodial_payables" => "0.00",
      "closing_organizer_deficits" => "0.00",
      "fee_revenue_net" => "0.00",
      "estimated_bpt_on_fee_revenue_estimate" => "0.00"
    )
  end

  # Regression spec for Finding #1: closed month is period-stable when a payout
  # is reversed in a later month or when late Stripe processing evidence arrives.
  it "keeps closed months immutable when a payout is reversed or late processing evidence arrives in a later month" do
    org = create(:organization)
    event = create(:event, organization: org)
    order, _item, capture = captured_order(
      event: event, at: october_start_utc + 1.day, subtotal: 10_000, fee: 600, processing_bearer: "organizer"
    )
    settlement = create(:settlement, event: event, organization: org)
    account = create(:connected_account, organization: org, provider: "manual", with_readiness_approval: false)
    payout = create(:payout,
      connected_account: account, settlement: settlement, event: event, organization: org,
      provider: "manual", provider_payout_id: "bank-oct-001", status: :paid,
      created_at: october_start_utc + 2.days,
      paid_at: october_start_utc + 5.days,
      amount_cents: 9_000, withheld_cents: 0, carried_withholding_cents: 0)

    # Snapshot October BEFORE November events occur (raw CSV bytes + parsed hashes)
    oct_before = fetch_csv(year: 2026, month: 10).map(&:to_h)
    oct_body_before = response.body.dup
    expect(oct_before.first).to include(
      "proceeds_collected" => "100.00",
      "organizer_processing_deducted" => "0.00",
      "organizer_payouts_made" => "90.00",
      "payout_reversals" => "0.00",
      "closing_custodial_liability" => "10.00",
      "stripe_processing_costs_informational" => "0.00"
    )

    # November event A: October payout is reversed via PayoutReconciler on Nov 5
    travel_to(november_start_utc + 5.days) do
      PayoutReconciler.call(
        payout: payout,
        actor: admin,
        status: "reversed",
        provider_payout_id: "bank-oct-001",
        evidence: {
          reference: "bank/rev-nov-001",
          confirmed_at: (november_start_utc + 4.days).iso8601,
          reason: "ACH returned by receiving bank"
        }
      )
    end

    # November event B: Late Stripe processing fee evidence arrives on Nov 6
    proc_component = create(:fee_component, order: order, kind: "processing", estimated: false,
      amount_cents: 320, provider_reference: "txn_late_1", created_at: november_start_utc + 6.days)
    StripeFeeEvidence.create!(
      payment: capture,
      fee_component: proc_component,
      context_digest: StripeProcessingFees.context_digest(capture),
      status: :verified,
      provider_charge_id: "ch_late_1",
      provider_balance_transaction_id: "txn_late_1",
      evidence_digest: "digest_late_1",
      amount_cents: order.total_cents,
      fee_cents: 320,
      net_cents: order.total_cents - 320,
      currency: "usd",
      verified_at: november_start_utc + 6.days
    )

    # Regenerate October: raw CSV bytes MUST be byte-for-byte identical!
    oct_after = fetch_csv(year: 2026, month: 10).map(&:to_h)
    expect(response.body).to eq(oct_body_before)
    expect(oct_after).to eq(oct_before)

    # November records both movements cleanly and reconciles to Settlements::Calculator
    nov = fetch_csv(year: 2026, month: 11).first.to_h
    expect(nov).to include(
      "opening_custodial_liability" => "10.00",
      "organizer_processing_deducted" => "3.20",
      "organizer_payouts_made" => "0.00",
      "payout_reversals" => "90.00",
      "closing_custodial_liability" => "96.80",
      "stripe_processing_costs_informational" => "3.20"
    )
    calc = Settlements::Calculator.call(event).attributes
    expect(CpaMonthlyReport.new(2026, 11).report[:rows].first[:closing_custodial_liability_cents])
      .to eq(settlement_unpaid_balance_cents(calc))
  end

  # Regression spec for Finding #2: adjustment-only orgs/events appear in opening
  # & closing liability, and unallocated legacy refunds are surfaced as exceptions.
  it "includes adjustment-only events and organizations in opening liability and flags unallocated legacy refunds" do
    adj_only_org = create(:organization)
    adj_only_event = create(:event, organization: adj_only_org)
    BalanceAdjustment.create!(
      organization: adj_only_org, event: adj_only_event, kind: "manual_credit", amount_cents: 4_500,
      currency: "usd", status: :posted, reason: "Opening event balance credit",
      created_at: october_start_utc + 2.days, effective_at: october_start_utc + 2.days
    )

    org_level_only = create(:organization)
    BalanceAdjustment.create!(
      organization: org_level_only, event: nil, kind: "manual_credit", amount_cents: 2_500,
      currency: "usd", status: :posted, reason: "Org-level opening balance credit",
      created_at: october_start_utc + 2.days, effective_at: october_start_utc + 2.days
    )

    legacy_org = create(:organization)
    legacy_event = create(:event, organization: legacy_org)
    order, _item, capture = captured_order(
      event: legacy_event, at: october_start_utc + 1.day, subtotal: 5_000, fee: 350
    )
    # Succeeded legacy refund with ZERO RefundItem allocations
    create(:refund, order: order, payment: capture, succeeded_at: november_start_utc + 2.days, amount_cents: 1_500)

    nov = fetch_csv(year: 2026, month: 11).map(&:to_h)
    by_key = nov.select { |row| row["row_type"] == "event" }.index_by { |row| [row["organization_id"], row["event_id"]] }

    expect(by_key[[adj_only_org.id.to_s, adj_only_event.id.to_s]]).to include(
      "opening_custodial_liability" => "45.00",
      "closing_custodial_liability" => "45.00",
      "reconciliation_exception_flag" => "no"
    )
    expect(by_key[[org_level_only.id.to_s, ""]]).to include(
      "opening_custodial_liability" => "25.00",
      "closing_custodial_liability" => "25.00",
      "reconciliation_exception_flag" => "no"
    )
    expect(by_key[[legacy_org.id.to_s, legacy_event.id.to_s]]).to include(
      "opening_custodial_liability" => "50.00",
      "proceeds_refunded" => "0.00",
      "unallocated_refunds_exception" => "15.00",
      "reconciliation_exception_flag" => "yes"
    )
    total = nov.find { |row| row["row_type"] == "total" }
    expect(total).to include(
      "unallocated_refunds_exception" => "15.00",
      "reconciliation_exception_flag" => "yes"
    )
  end

  # Regression spec for Finding #3: settlement bridge for organizer-direct Clover
  # sales, exact negative-balance reconciliation (no double-counting), and
  # disputes scoped by disputes.payment_id.
  it "bridges non-custodial Clover sales to Settlements::Calculator, reconciles negative balances without double-counting, and scopes disputes by payment_id" do
    org = create(:organization)
    event = create(:event, organization: org)

    # 1. Custodial Stripe sale ($100) + organizer-direct Clover sale ($40) on same event
    stripe_order, _item, live_capture = captured_order(
      event: event, at: october_start_utc + 1.day, subtotal: 10_000, fee: 600
    )
    captured_order(
      event: event, at: october_start_utc + 2.days, subtotal: 4_000, fee: 0,
      provider: "boh_clover", environment: nil, payment_method: "door_card"
    )

    # 2. A test payment on the SAME Stripe order has a lost dispute ($25) — must NOT enter custodial chargebacks!
    test_payment = create(:payment, :succeeded, order: stripe_order, provider: "stripe", provider_environment: "test")
    Dispute.create!(
      order: stripe_order, payment: test_payment, provider: "stripe", provider_dispute_id: "dp_test_ignored",
      amount_cents: 2_500, currency: "usd", status: :lost,
      opened_at: october_start_utc + 3.days, closed_at: october_start_utc + 4.days
    )

    # 3. Overpay custodial payout ($120 paid on $100 custodial proceeds) -> -$20 custodial shortfall
    settlement = create(:settlement, event: event, organization: org)
    account = create(:connected_account, organization: org, provider: "manual", with_readiness_approval: false)
    create(:payout,
      connected_account: account, settlement: settlement, event: event, organization: org,
      provider: "manual", status: :paid, paid_at: october_start_utc + 5.days,
      amount_cents: 12_000, withheld_cents: 0, carried_withholding_cents: 0)

    oct_data = CpaMonthlyReport.new(2026, 10).report
    row = oct_data[:rows].first

    # Custodial liability reflects ONLY Stripe live capture ($100) - payout ($120) = -$20; test dispute excluded
    expect(row[:proceeds_collected_cents]).to eq(10_000)
    expect(row[:chargebacks_cents]).to eq(0)
    expect(row[:closing_custodial_liability_cents]).to eq(-2_000)
    # The calculator offsets the organizer-terminal Clover sale itself (organizer custody), so the
    # bridge carries only the non-agent test dispute (-$25).
    expect(row[:non_custodial_settlement_bridge_cents]).to eq(-2_500)

    calc = Settlements::Calculator.call(event).attributes
    # Settlements::Calculator has $100 + ($40 Clover - $40 organizer custody) - $25 dispute - $120 paid = -$45
    expect(calc[:negative_balance_cents]).to eq(4_500)
    expect(settlement_unpaid_balance_cents(calc)).to eq(-4_500)
    expect(row[:closing_custodial_liability_cents] - row[:ending_reserve_balance_cents] + row[:non_custodial_settlement_bridge_cents])
      .to eq(settlement_unpaid_balance_cents(calc))
  end

  # Regression spec for Finding #4: totals separate custodial payables from
  # organizer deficits and never net unrelated organizers against each other.
  it "separates custodial payables and organizer deficits per organization without netting unrelated organizers" do
    org_a = create(:organization)
    event_a1 = create(:event, organization: org_a)
    event_a2 = create(:event, organization: org_a)
    # Org A Event 1: +$500; Org A Event 2: -$100 (offset allowed within Org A -> Org A net = +$400 payable)
    captured_order(event: event_a1, at: october_start_utc + 1.day, subtotal: 50_000, fee: 2_600)
    BalanceAdjustment.create!(
      organization: org_a, event: event_a2, kind: "manual_debit", amount_cents: -10_000,
      currency: "usd", status: :posted, reason: "Same-org deficit",
      created_at: october_start_utc + 2.days, effective_at: october_start_utc + 2.days
    )

    org_b = create(:organization)
    event_b = create(:event, organization: org_b)
    # Org B: -$200 deficit (MUST NOT net against Org A's +$400 payable!)
    BalanceAdjustment.create!(
      organization: org_b, event: event_b, kind: "manual_debit", amount_cents: -20_000,
      currency: "usd", status: :posted, reason: "Unrelated org deficit",
      created_at: october_start_utc + 2.days, effective_at: october_start_utc + 2.days
    )

    csv = fetch_csv(year: 2026, month: 10)
    total = csv.find { |row| row["row_type"] == "total" }.to_h
    expect(total).to include(
      "closing_custodial_liability" => "200.00",
      "closing_custodial_payables" => "400.00",
      "closing_organizer_deficits" => "200.00"
    )
  end

  it "reconciles platform mixed-cart processing splits, organizer-borne processing, and general adjustments with Settlements::Calculator" do
    org = create(:organization)
    event = create(:event, organization: org)
    # Order 1: organizer-borne processing ($1.80)
    order1, = captured_order(event: event, at: october_start_utc + 1.day, subtotal: 5_000, fee: 350, processing_bearer: "organizer")
    create(:fee_component, order: order1, kind: "processing", estimated: false, amount_cents: 180,
      created_at: october_start_utc + 1.day)

    # Order 2: platform-borne mixed cart ($20 ticket + $10 add-on = $30, processing $90 -> $60 platform, $30 organizer)
    catalog_item = CatalogItem.create!(event: event, name: "Event Tee", kind: :add_on, price_cents: 1_000, inventory_quantity: 10)
    order2 = create(:order, :completed, event: event, completed_at: october_start_utc + 2.days,
      currency: "usd", subtotal_cents: 3_000, discount_cents: 0, service_fee_cents: 0,
      organizer_fee_cents: 0, total_cents: 3_000, processing_fee_bearer_snapshot: "platform")
    create(:order_item, order: order2, quantity: 1, unit_price_cents: 2_000, subtotal_cents: 2_000,
      discount_cents: 0, fee_cents: 0, organizer_proceeds_cents: 2_000)
    create(:order_item, order: order2, item_kind: :add_on, ticket_type: nil, catalog_item: catalog_item,
      name: "Event Tee", quantity: 1, unit_price_cents: 1_000, subtotal_cents: 1_000,
      discount_cents: 0, fee_cents: 0, organizer_proceeds_cents: 1_000)
    create(:payment, :succeeded, order: order2, provider: "stripe", provider_environment: "live",
      amount_cents: 3_000, created_at: october_start_utc + 2.days)
    create(:fee_component, order: order2, kind: "processing", estimated: false, amount_cents: 90,
      created_at: october_start_utc + 2.days)

    BalanceAdjustment.create!(
      organization: org, event: event, kind: "manual_debit", amount_cents: -250, currency: "usd",
      status: :posted, reason: "Reconciled fee debit",
      created_at: october_start_utc + 2.days, effective_at: october_start_utc + 2.days
    )
    BalanceAdjustment.create!(
      organization: org, event: event, kind: "reserve_hold", amount_cents: -500, currency: "usd",
      status: :posted, reason: "Reserve hold",
      created_at: october_start_utc + 2.days, effective_at: october_start_utc + 2.days
    )

    row = CpaMonthlyReport.new(2026, 10).report[:rows].first
    expect(row[:w9_nonprofit_classification]).to be(false)
    expect(row[:drt_exemption_verified]).to eq("not_tracked")
    expect(row[:organizer_processing_deducted_cents]).to eq(180 + 30)
    expect(row[:stripe_processing_costs_cents]).to eq(180 + 90)
    expect(row[:other_adjustments_cents]).to eq(-250)
    expect(row[:closing_custodial_liability_cents]).to eq(8_000 - 210 - 250)
    expect(row[:ending_reserve_balance_cents]).to eq(500)

    calc = Settlements::Calculator.call(event).attributes
    expect(row[:closing_custodial_liability_cents] - row[:ending_reserve_balance_cents])
      .to eq(settlement_unpaid_balance_cents(calc))
    expect(row[:ending_reserve_balance_cents]).to eq(calc[:reserve_cents])
  end

  it "enforces Guam timezone month boundaries, P.L. 38-136 rate schedule, and excludes test, simulated, cash, Clover, and non-USD sales" do
    org = create(:organization)
    event = create(:event, organization: org)

    captured_order(event: event, at: october_start_utc - 1.second, subtotal: 2_000, fee: 200)
    captured_order(event: event, at: october_start_utc, subtotal: 3_000, fee: 250)
    captured_order(event: event, at: october_start_utc + 1.hour, subtotal: 4_000, fee: 300, environment: "test")
    captured_order(event: event, at: october_start_utc + 1.hour, subtotal: 4_000, fee: 300, environment: "simulate")
    captured_order(event: event, at: october_start_utc + 1.hour, subtotal: 4_000, fee: 300, provider: "door_cash", payment_method: "door_cash")
    captured_order(event: event, at: october_start_utc + 1.hour, subtotal: 4_000, fee: 300, currency: "jpy")
    captured_order(event: event, at: october_start_utc + 1.hour, subtotal: 4_000, fee: 300, environment: nil, payment_id: "sim_legacy")

    sept = fetch_csv(year: 2026, month: 9)
    expect(sept.first.to_h).to include(
      "month" => "2026-09",
      "opening_custodial_liability" => "0.00",
      "proceeds_collected" => "20.00",
      "closing_custodial_liability" => "20.00",
      "fee_revenue_gross" => "2.00",
      "estimated_bpt_rate_pct" => "4.50",
      "estimated_bpt_on_fee_revenue_estimate" => "0.09"
    )

    oct = fetch_csv(year: 2026, month: 10)
    expect(oct.first.to_h).to include(
      "month" => "2026-10",
      "opening_custodial_liability" => "20.00",
      "proceeds_collected" => "30.00",
      "closing_custodial_liability" => "50.00",
      "fee_revenue_gross" => "2.50",
      "estimated_bpt_rate_pct" => "4.00",
      "estimated_bpt_on_fee_revenue_estimate" => "0.10"
    )
  end

  it "neutralizes formula-injection strings while preserving negative numeric Amount cells" do
    expect(SpreadsheetExport.safe_value("=SUM(A1:A2)")).to eq("\t=SUM(A1:A2)")
    expect(SpreadsheetExport.safe_value(FinanceExports.money(-110))).to eq("-1.10")

    allow_any_instance_of(CpaMonthlyReport).to receive(:csv_rows).and_return([
      ["event", "2026-10", 1, 2, "yes", "not_tracked", "=HYPERLINK(\"http://evil.invalid\")",
        FinanceExports.money(-110), *Array.new(15, FinanceExports.money(0)), "no", "", "",
        *Array.new(9, FinanceExports.money(0)), "USD"]
    ])
    get export_path, params: { year: 2026, month: 10 }, headers: auth_headers(admin)
    expect(response).to have_http_status(:ok)
    row = CSV.parse(response.body, headers: true).first
    expect(row["nonprofit_exemption_note"]).to eq("\t=HYPERLINK(\"http://evil.invalid\")")
    expect(row["opening_custodial_liability"]).to eq("-1.10")
  end

  it "returns JSON preview for admins, rejects non-admins, and rejects invalid months" do
    non_admin = create(:user)
    [json_path, export_path].each do |endpoint|
      get endpoint, params: { year: 2026, month: 10 }, headers: auth_headers(non_admin)
      expect(response).to have_http_status(:forbidden)
    end

    get json_path, params: { year: 2026, month: 10 }, headers: auth_headers(admin)
    expect(response).to have_http_status(:ok)
    expect(response.headers["Cache-Control"]).to include("no-store")
    expect(response.parsed_body).to include(
      "year" => 2026, "month" => 10, "period" => "2026-10", "timezone" => "Pacific/Guam", "bpt_rate_pct" => "4.00"
    )
    expect(response.parsed_body["bpt_rate_note"]).to include("P.L. 38-136")

    [nil, "0", "13", "abc"].each do |bad_month|
      get export_path, params: { year: 2026, month: bad_month }, headers: auth_headers(admin)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to eq("Choose a month from 1 to 12")
    end
  end

  # Round 2 Finding #1: Reversal confirmed in Nov with bank evidence dated Oct
  # stays in Nov (labelled "relates to Oct 2026") while Oct stays byte-identical;
  # missing reversal audit evidence flags an exception instead of using updated_at.
  it "books back-dated payout reversals by audit recording time with prior-period label and flags missing reversal audits" do
    org = create(:organization)
    event = create(:event, organization: org)
    captured_order(event: event, at: october_start_utc + 1.day, subtotal: 10_000, fee: 600)
    settlement = create(:settlement, event: event, organization: org)
    account = create(:connected_account, organization: org, provider: "manual", with_readiness_approval: false)
    payout = create(:payout,
      connected_account: account, settlement: settlement, event: event, organization: org,
      provider: "manual", provider_payout_id: "bank-oct-r2-1", status: :paid,
      created_at: october_start_utc + 2.days, paid_at: october_start_utc + 5.days,
      amount_cents: 9_000, withheld_cents: 0, carried_withholding_cents: 0)

    oct_before = fetch_csv(year: 2026, month: 10).map(&:to_h)
    oct_body_before = response.body.dup
    expect(oct_before.first).to include(
      "organizer_payouts_made" => "90.00",
      "payout_reversals" => "0.00",
      "closing_custodial_liability" => "10.00"
    )

    # Reconciled in November (Nov 5), but bank confirmation evidence is back-dated to October (Oct 20)!
    travel_to(november_start_utc + 5.days) do
      PayoutReconciler.call(
        payout: payout,
        actor: admin,
        status: "reversed",
        provider_payout_id: "bank-oct-r2-1",
        evidence: {
          reference: "bank/rev-backdated-oct",
          confirmed_at: (october_start_utc + 20.days).iso8601,
          reason: "ACH returned with October bank date"
        }
      )
    end

    # October raw CSV bytes MUST stay byte-identical (not rewritten from $10 to $100!)
    oct_after = fetch_csv(year: 2026, month: 10).map(&:to_h)
    expect(response.body).to eq(oct_body_before)
    expect(oct_after).to eq(oct_before)

    # November books the reversal with a clear prior-period label
    nov = fetch_csv(year: 2026, month: 11).first.to_h
    expect(nov).to include(
      "opening_custodial_liability" => "10.00",
      "payout_reversals" => "90.00",
      "closing_custodial_liability" => "100.00",
      "reconciliation_exception_flag" => "no"
    )
    expect(nov["prior_period_note"]).to include("Payout reversal relates to Oct 2026")

    # Separate event (CodeRabbit #1): payout paid in Oct, then reversed in Nov
    # WITHOUT a reversal audit row MUST leave October's raw CSV byte-identical
    # (never inject current-status exceptions into closed-month CSV or use updated_at),
    # and surface the anomaly in top-level JSON `current_integrity_alerts`.
    unverified_event = create(:event, organization: org)
    captured_order(event: unverified_event, at: october_start_utc + 1.day, subtotal: 10_000, fee: 600)
    unverified_settlement = create(:settlement, event: unverified_event, organization: org)
    unverified_payout = create(:payout,
      connected_account: account, settlement: unverified_settlement, event: unverified_event, organization: org,
      provider: "manual", provider_payout_id: "bank-oct-no-audit", status: :paid,
      created_at: october_start_utc + 2.days, paid_at: october_start_utc + 5.days,
      amount_cents: 9_000, withheld_cents: 0, carried_withholding_cents: 0)

    fetch_csv(year: 2026, month: 10)
    oct_before_auditless = response.body.dup

    # Corrupt/auditless reversal in November (no reversal AuditLog row)
    unverified_payout.update_columns(status: Payout.statuses.fetch("reversed"), updated_at: november_start_utc + 3.days)

    fetch_csv(year: 2026, month: 10)
    expect(response.body).to eq(oct_before_auditless)

    nov_rows = fetch_csv(year: 2026, month: 11).map(&:to_h)
    unverified_row = nov_rows.find { |row| row["event_id"] == unverified_event.id.to_s }
    expect(unverified_row).to include(
      "payout_reversals" => "0.00",
      "reconciliation_exception_flag" => "no"
    )
    get json_path, params: { year: 2026, month: 11 }, headers: auth_headers(admin)
    alerts = response.parsed_body["current_integrity_alerts"]
    expect(alerts).to include(
      "as_of" => "current_at_export_time",
      "excluded_from_closed_month_csv" => true,
      "has_alerts" => true,
      "missing_reversal_audit_total_cents" => 9_000
    )
    expect(alerts["summary"]).to include("Reversed payout(s) missing reversal audit evidence ($90.00)")
  end

  # Round 2 Finding #2: Processing fee period uses immutable fee_components.created_at,
  # independent of current stripe_fee_evidences.status (e.g. moving to review_required).
  it "keeps processing fee period immutable when StripeFeeEvidence transitions to review_required" do
    org = create(:organization)
    event = create(:event, organization: org)
    order, _item, capture = captured_order(
      event: event, at: october_start_utc + 1.day, subtotal: 10_000, fee: 600, processing_bearer: "organizer"
    )
    # Component created in October, evidence verified in November (reproduces the fallback trap)
    component = create(:fee_component, order: order, kind: "processing", estimated: false,
      amount_cents: 320, provider_reference: "txn_flip_1", created_at: october_start_utc + 25.days)
    evidence = StripeFeeEvidence.create!(
      payment: capture, fee_component: component,
      context_digest: StripeProcessingFees.context_digest(capture),
      status: :verified, provider_charge_id: "ch_flip_1", provider_balance_transaction_id: "txn_flip_1",
      evidence_digest: "digest_flip_1", amount_cents: order.total_cents, fee_cents: 320,
      net_cents: order.total_cents - 320, currency: "usd",
      verified_at: november_start_utc + 2.days
    )

    oct_before = fetch_csv(year: 2026, month: 10).map(&:to_h)
    oct_body_before = response.body.dup
    nov_before = fetch_csv(year: 2026, month: 11).map(&:to_h)
    nov_body_before = response.body.dup
    expect(oct_before.first).to include(
      "organizer_processing_deducted" => "3.20",
      "stripe_processing_costs_informational" => "3.20"
    )
    expect(nov_before.first).to include(
      "organizer_processing_deducted" => "0.00",
      "stripe_processing_costs_informational" => "0.00"
    )

    # Later evidence flips from verified -> review_required: NEITHER month may change!
    evidence.update!(status: :review_required, last_error_code: "provider_fee_evidence_changed")
    expect(fetch_csv(year: 2026, month: 10).map(&:to_h)).to eq(oct_before)
    expect(response.body).to eq(oct_body_before)
    expect(fetch_csv(year: 2026, month: 11).map(&:to_h)).to eq(nov_before)
    expect(response.body).to eq(nov_body_before)

    # Second event: processing fee recorded in November for an October order stays
    # in November (labelled "Processing fee relates to Oct 2026") even if flipped.
    event2 = create(:event, organization: org)
    order2, _item2, capture2 = captured_order(
      event: event2, at: october_start_utc + 1.day, subtotal: 10_000, fee: 600, processing_bearer: "organizer"
    )
    oct2_before = fetch_csv(year: 2026, month: 10).map(&:to_h).find { |r| r["event_id"] == event2.id.to_s }
    oct2_body_before = response.body.dup
    comp2 = create(:fee_component, order: order2, kind: "processing", estimated: false,
      amount_cents: 320, provider_reference: "txn_late_r2", created_at: november_start_utc + 3.days)
    ev2 = StripeFeeEvidence.create!(
      payment: capture2, fee_component: comp2,
      context_digest: StripeProcessingFees.context_digest(capture2),
      status: :verified, provider_charge_id: "ch_late_r2", provider_balance_transaction_id: "txn_late_r2",
      evidence_digest: "digest_late_r2", amount_cents: order2.total_cents, fee_cents: 320,
      net_cents: order2.total_cents - 320, currency: "usd",
      verified_at: november_start_utc + 3.days
    )
    ev2.update!(status: :review_required, last_error_code: "provider_fee_evidence_changed")
    oct2_after = fetch_csv(year: 2026, month: 10).map(&:to_h).find { |r| r["event_id"] == event2.id.to_s }
    expect(response.body).to eq(oct2_body_before)
    expect(oct2_after).to eq(oct2_before)

    nov2 = fetch_csv(year: 2026, month: 11).map(&:to_h).find { |r| r["event_id"] == event2.id.to_s }
    expect(nov2).to include("organizer_processing_deducted" => "3.20")
    expect(nov2["prior_period_note"]).to include("Processing fee relates to Oct 2026")
  end

  # Round 2 Finding #3: Adjustments linked to an open custodial dispute are
  # included immediately regardless of dispute outcome; back-dated adjustments
  # book in their recording month with a prior-period label.
  it "scopes dispute-linked adjustments by immutable payment custody independent of dispute outcome and prevents back-dated adjustments from rewriting closed months" do
    org = create(:organization)
    event = create(:event, organization: org)
    order, _item, capture = captured_order(
      event: event, at: october_start_utc + 1.day, subtotal: 10_000, fee: 600
    )
    dispute = Dispute.create!(
      order: order, payment: capture, provider: "stripe", provider_dispute_id: "dp_open_r2",
      amount_cents: 2_000, currency: "usd", status: :open,
      opened_at: october_start_utc + 3.days, closed_at: nil
    )
    # $1 debit linked to the OPEN Stripe dispute recorded in October
    BalanceAdjustment.create!(
      organization: org, event: event, order: order, dispute: dispute,
      kind: "manual_debit", amount_cents: -100, currency: "usd", status: :posted,
      reason: "Dispute handling debit while open",
      created_at: october_start_utc + 4.days, effective_at: october_start_utc + 4.days
    )

    oct_before = fetch_csv(year: 2026, month: 10).map(&:to_h)
    oct_body_before = response.body.dup
    expect(oct_before.first).to include(
      "proceeds_collected" => "100.00",
      "other_adjustments" => "-1.00",
      "chargebacks" => "0.00",
      "closing_custodial_liability" => "99.00"
    )

    # In November, the dispute transitions open -> lost AND an admin posts a
    # back-dated adjustment whose effective_at is October!
    dispute.update!(status: :lost, closed_at: november_start_utc + 2.days)
    BalanceAdjustment.create!(
      organization: org, event: event, kind: "manual_debit", amount_cents: -500,
      currency: "usd", status: :posted, reason: "Late fee adjustment back-dated to Oct",
      created_at: november_start_utc + 4.days, effective_at: october_start_utc + 25.days
    )

    # October raw CSV bytes MUST remain byte-identical!
    expect(fetch_csv(year: 2026, month: 10).map(&:to_h)).to eq(oct_before)
    expect(response.body).to eq(oct_body_before)

    nov = fetch_csv(year: 2026, month: 11).first.to_h
    expect(nov).to include(
      "opening_custodial_liability" => "99.00",
      "chargebacks" => "20.00",
      "other_adjustments" => "-5.00",
      "closing_custodial_liability" => "74.00"
    )
    expect(nov["prior_period_note"]).to include("Chargeback relates to Oct 2026")
    expect(nov["prior_period_note"]).to include("Adjustment relates to Oct 2026")
  end

  # Round 2 Finding #4: Paid and reversed payouts on adjustment-only events are
  # attributed immediately, independent of whether a Stripe order exists.
  it "attributes paid and reversed payouts on adjustment-only events without requiring a Stripe order" do
    org = create(:organization)
    event = create(:event, organization: org)
    BalanceAdjustment.create!(
      organization: org, event: event, kind: "manual_credit", amount_cents: 4_500,
      currency: "usd", status: :posted, reason: "Adjustment-only credit",
      created_at: october_start_utc + 1.day, effective_at: october_start_utc + 1.day
    )
    settlement = create(:settlement, event: event, organization: org)
    account = create(:connected_account, organization: org, provider: "manual", with_readiness_approval: false)
    payout = create(:payout,
      connected_account: account, settlement: settlement, event: event, organization: org,
      provider: "manual", provider_payout_id: "bank-adj-only-1", status: :paid,
      created_at: october_start_utc + 2.days, paid_at: october_start_utc + 3.days,
      amount_cents: 4_500, withheld_cents: 0, carried_withholding_cents: 0)

    oct_before = fetch_csv(year: 2026, month: 10).map(&:to_h)
    oct_body_before = response.body.dup
    expect(oct_before.first).to include(
      "other_adjustments" => "45.00",
      "organizer_payouts_made" => "45.00",
      "closing_custodial_liability" => "0.00",
      "closing_custodial_payables" => "0.00"
    )

    # Later in November: first Stripe sale arrives AND the October payout is reversed
    captured_order(event: event, at: november_start_utc + 2.days, subtotal: 10_000, fee: 600)
    travel_to(november_start_utc + 4.days) do
      PayoutReconciler.call(
        payout: payout,
        actor: admin,
        status: "reversed",
        provider_payout_id: "bank-adj-only-1",
        evidence: {
          reference: "bank/rev-adj-only",
          confirmed_at: (november_start_utc + 4.days).iso8601,
          reason: "Returned transfer on adjustment-only event"
        }
      )
    end

    # October raw CSV bytes stay byte-identical even after a Stripe order arrives in November!
    expect(fetch_csv(year: 2026, month: 10).map(&:to_h)).to eq(oct_before)
    expect(response.body).to eq(oct_body_before)

    nov = fetch_csv(year: 2026, month: 11).first.to_h
    expect(nov).to include(
      "opening_custodial_liability" => "0.00",
      "proceeds_collected" => "100.00",
      "payout_reversals" => "45.00",
      "closing_custodial_liability" => "145.00"
    )
    calc = Settlements::Calculator.call(event).attributes
    expect(CpaMonthlyReport.new(2026, 11).report[:rows].first[:closing_custodial_liability_cents])
      .to eq(settlement_unpaid_balance_cents(calc))
  end

  # Round 2 Finding #5: Bridge includes adjustments linked to non-custodial orders
  # and surfaces Clover-only events, preserving the exact identity against
  # Settlements::Calculator across mixed tenders.
  it "keeps a completed legacy order with no payment method in the bridge" do
    org = create(:organization)
    event = create(:event, organization: org)
    # A $50 legacy order awaiting payment backfill: no payment method, no payment row yet.
    order = create(:order, :completed, event: event, completed_at: october_start_utc + 1.day, currency: "usd",
      payment_method: nil, subtotal_cents: 5_000, service_fee_cents: 0, total_cents: 5_000)
    create(:order_item, order: order, quantity: 1, unit_price_cents: 5_000, subtotal_cents: 5_000, fee_cents: 0,
      organizer_proceeds_cents: 5_000)

    row = CpaMonthlyReport.new(2026, 10).report[:rows].find { |entry| entry[:event_id] == event.id }
    calc = Settlements::Calculator.call(event).attributes
    expect(settlement_unpaid_balance_cents(calc)).to eq(5_000)
    expect(row).to be_present
    expect(row[:non_custodial_settlement_bridge_cents]).to eq(5_000)
    expect(row[:closing_custodial_liability_cents] - row[:ending_reserve_balance_cents] + row[:non_custodial_settlement_bridge_cents])
      .to eq(settlement_unpaid_balance_cents(calc))
  end

  it "reconciles mixed-tender events (Stripe + Clover + door cash + Clover-linked debit) and Clover-only events exactly with Settlements::Calculator" do
    org = create(:organization)
    mixed_event = create(:event, organization: org)

    # $100 Stripe + $40 Clover + $20 door cash + $5 Clover-linked manual_debit
    captured_order(event: mixed_event, at: october_start_utc + 1.day, subtotal: 10_000, fee: 600)
    clover_order, = captured_order(
      event: mixed_event, at: october_start_utc + 2.days, subtotal: 4_000, fee: 0,
      provider: "boh_clover", environment: nil, payment_method: "door_card"
    )
    captured_order(
      event: mixed_event, at: october_start_utc + 2.days, subtotal: 2_000, fee: 0,
      provider: "door_cash", environment: nil, payment_method: "door_cash"
    )
    BalanceAdjustment.create!(
      organization: org, event: mixed_event, order: clover_order,
      kind: "manual_debit", amount_cents: -500, currency: "usd", status: :posted,
      reason: "Clover terminal adjustment",
      created_at: october_start_utc + 3.days, effective_at: october_start_utc + 3.days
    )

    # Separate Clover-only event (zero Stripe orders, zero adjustments, zero payouts)
    clover_only_event = create(:event, organization: org)
    captured_order(
      event: clover_only_event, at: october_start_utc + 2.days, subtotal: 4_000, fee: 0,
      provider: "boh_clover", environment: nil, payment_method: "door_card"
    )

    oct_report = CpaMonthlyReport.new(2026, 10).report
    by_event = oct_report[:rows].index_by { |r| r[:event_id] }

    mixed_row = by_event.fetch(mixed_event.id)
    expect(mixed_row[:closing_custodial_liability_cents]).to eq(10_000)
    # The Clover sale is organizer custody in the calculator; only the $5 Clover-linked debit bridges.
    expect(mixed_row[:non_custodial_settlement_bridge_cents]).to eq(-500)
    mixed_calc = Settlements::Calculator.call(mixed_event).attributes
    expect(settlement_unpaid_balance_cents(mixed_calc)).to eq(9_500)
    expect(mixed_row[:closing_custodial_liability_cents] - mixed_row[:ending_reserve_balance_cents] + mixed_row[:non_custodial_settlement_bridge_cents])
      .to eq(settlement_unpaid_balance_cents(mixed_calc))

    # A Clover-only event owes the organizer nothing through HåfaPass: their processor paid them.
    clover_calc = Settlements::Calculator.call(clover_only_event).attributes
    expect(settlement_unpaid_balance_cents(clover_calc)).to eq(0)
    clover_only_row = by_event[clover_only_event.id]
    if clover_only_row
      expect(clover_only_row[:closing_custodial_liability_cents]).to eq(0)
      expect(clover_only_row[:non_custodial_settlement_bridge_cents]).to eq(0)
    end
  end

  # Round 2 Minors #1–#3: current-at-export W-9 label, cumulative unallocated
  # refund visibility in later months, and pre-April 2018 BPT rate not_supported.
  it "surfaces cumulative unallocated refunds in later months, labels W-9 as current at export time, and marks pre-April 2018 Guam BPT rates not_supported" do
    org = create(:organization)
    event = create(:event, organization: org)
    order, _item, capture = captured_order(
      event: event, at: october_start_utc + 1.day, subtotal: 5_000, fee: 350
    )
    # Unallocated legacy refund in November ($15.00)
    create(:refund, order: order, payment: capture, succeeded_at: november_start_utc + 2.days, amount_cents: 1_500)

    # In December, in-month unallocated is $0.00 but cumulative is STILL $15.00
    dec_csv = fetch_csv(year: 2026, month: 12).map(&:to_h)
    dec_event = dec_csv.find { |r| r["row_type"] == "event" }
    dec_total = dec_csv.find { |r| r["row_type"] == "total" }
    expect(dec_event).to include(
      "unallocated_refunds_exception" => "0.00",
      "cumulative_unallocated_refunds_exception" => "15.00",
      "reconciliation_exception_flag" => "yes"
    )
    expect(dec_event["reconciliation_exception_note"]).to include("$15.00 cumulative ($0.00 in month)")
    expect(dec_total).to include(
      "unallocated_refunds_exception" => "0.00",
      "cumulative_unallocated_refunds_exception" => "15.00",
      "reconciliation_exception_flag" => "yes"
    )

    # Minor #1: JSON explicitly labels W-9 classification as current at export time
    get json_path, params: { year: 2026, month: 12 }, headers: auth_headers(admin)
    expect(response.parsed_body["w9_classification_as_of"]).to eq("current_at_export_time")

    # Minor #3: 5.00% applies Apr 2018 – Sep 2025 (P.L. 34-87); earlier periods are not_supported
    apr_2018 = CpaMonthlyReport.new(2018, 4)
    expect(apr_2018.bpt_rate_bps).to eq(500)
    expect(apr_2018.bpt_rate_pct).to eq("5.00")
    expect(apr_2018.bpt_rate_note).to include("P.L. 34-87")

    mar_2018 = CpaMonthlyReport.new(2018, 3)
    expect(mar_2018.bpt_rate_bps).to be_nil
    expect(mar_2018.bpt_rate_pct).to eq("not_supported")
    expect(mar_2018.bpt_rate_note).to include("before April 2018")

    mar_csv = fetch_csv(year: 2018, month: 3).first.to_h
    expect(mar_csv).to include(
      "estimated_bpt_rate_pct" => "not_supported",
      "estimated_bpt_on_fee_revenue_estimate" => ""
    )
  end

  # Round 3 Finding #1: Late Stripe capture backfill in November for an October
  # legacy order leaves October raw CSV bytes byte-identical and books the
  # custodial reclassification + fees in November with a prior-period label.
  it "leaves October byte-identical when a legacy order's Stripe capture is backfilled in November and labels November" do
    org = create(:organization)
    event = create(:event, organization: org)

    # Legacy completed October order with NO Payment row yet ($50 proceeds, $2.50 platform fee)
    legacy_order = create(:order, :completed,
      event: event, completed_at: october_start_utc + 10.days, created_at: october_start_utc + 10.days,
      currency: "usd", payment_method: "stripe", stripe_payment_intent_id: "pi_legacy_oct_1",
      subtotal_cents: 5_000, discount_cents: 0, service_fee_cents: 250, organizer_fee_cents: 0,
      total_cents: 5_250, processing_fee_bearer_snapshot: "platform")
    create(:order_item,
      order: legacy_order, quantity: 1, unit_price_cents: 5_000, subtotal_cents: 5_000,
      discount_cents: 0, fee_cents: 250, organizer_fee_cents: 0, organizer_proceeds_cents: 5_000)
    create(:fee_component, order: legacy_order, kind: "platform", estimated: false, amount_cents: 250,
      created_at: october_start_utc + 10.days)

    oct_before = fetch_csv(year: 2026, month: 10).map(&:to_h)
    oct_body_before = response.body.dup
    expect(oct_before.first).to include(
      "proceeds_collected" => "0.00",
      "closing_custodial_liability" => "0.00",
      "non_custodial_settlement_bridge" => "50.00",
      "fee_revenue_gross" => "0.00"
    )

    # In November, StripeWebhookProcessor#backfill_legacy_payment creates the Payment row
    travel_to(november_start_utc + 5.days) do
      legacy_order.payments.create!(
        provider: "stripe",
        provider_payment_id: "pi_legacy_oct_1",
        idempotency_key: "legacy:order:#{legacy_order.id}",
        amount_cents: legacy_order.total_cents,
        currency: "usd",
        status: :succeeded,
        succeeded_at: legacy_order.completed_at
      )
    end

    # Regenerating October MUST produce byte-identical raw CSV!
    fetch_csv(year: 2026, month: 10)
    expect(response.body).to eq(oct_body_before)

    # November books the reclassification into custodial proceeds + fees and drops the bridge to $0
    nov = fetch_csv(year: 2026, month: 11).first.to_h
    expect(nov).to include(
      "opening_custodial_liability" => "0.00",
      "proceeds_collected" => "50.00",
      "closing_custodial_liability" => "50.00",
      "non_custodial_settlement_bridge" => "0.00",
      "fee_revenue_gross" => "2.50"
    )
    expect(nov["prior_period_note"]).to include("Stripe capture backfill relates to Oct 2026")

    nov_row = CpaMonthlyReport.new(2026, 11).report[:rows].first
    calc = Settlements::Calculator.call(event).attributes
    expect(nov_row[:closing_custodial_liability_cents] - nov_row[:ending_reserve_balance_cents] + nov_row[:non_custodial_settlement_bridge_cents])
      .to eq(settlement_unpaid_balance_cents(calc))
  end

  # Round 3 Finding #2: DataRetention.anonymize! on AuditLog rows clears
  # before_data/after_data/metadata; regenerating both October and November
  # MUST remain byte-identical with no paid fallback or missing-audit alert.
  it "keeps October and November CSVs byte-identical after DataRetention.anonymize! redacts payout reconciliation audits" do
    org = create(:organization)
    event = create(:event, organization: org)
    captured_order(event: event, at: october_start_utc + 1.day, subtotal: 10_000, fee: 600)
    settlement = create(:settlement, event: event, organization: org)
    account = create(:connected_account, organization: org, provider: "manual", with_readiness_approval: false)
    payout = create(:payout,
      connected_account: account, settlement: settlement, event: event, organization: org,
      provider: "manual", status: :processing, created_at: october_start_utc + 2.days,
      paid_at: nil, amount_cents: 10_000, withheld_cents: 0, carried_withholding_cents: 0)

    # Paid reconciled in November (Nov 2) with October bank date (Oct 25), then reversed Nov 10
    travel_to(november_start_utc + 2.days) do
      PayoutReconciler.call(
        payout: payout,
        actor: admin,
        status: "paid",
        provider_payout_id: "bank-redact-001",
        evidence: {
          reference: "bank/paid-redact",
          confirmed_at: (october_start_utc + 25.days).iso8601,
          reason: "Bank wire confirmed",
          approved_payee_confirmed: true,
          approved_tax_payee_confirmed: true
        }
      )
    end
    travel_to(november_start_utc + 10.days) do
      PayoutReconciler.call(
        payout: payout.reload,
        actor: admin,
        status: "reversed",
        provider_payout_id: "bank-redact-001",
        evidence: {
          reference: "bank/rev-redact",
          confirmed_at: (october_start_utc + 28.days).iso8601,
          reason: "ACH returned"
        }
      )
    end

    fetch_csv(year: 2026, month: 10)
    oct_body_before = response.body.dup
    fetch_csv(year: 2026, month: 11)
    nov_body_before = response.body.dup

    # Redact all payout audit logs via DataRetention.anonymize! (wipes before_data, after_data, metadata)
    allow(DataRetention).to receive(:ensure_destructive_enabled!)
    AuditLog.where(auditable: payout).find_each { |log| DataRetention.anonymize!(log) }
    expect(AuditLog.where(auditable: payout).pluck(:after_data)).to all(eq({}))

    # Regenerate BOTH months — raw CSV bytes MUST be byte-for-byte identical!
    fetch_csv(year: 2026, month: 10)
    expect(response.body).to eq(oct_body_before)
    fetch_csv(year: 2026, month: 11)
    expect(response.body).to eq(nov_body_before)

    # No false missing-audit alert after redaction
    get json_path, params: { year: 2026, month: 11 }, headers: auth_headers(admin)
    expect(response.parsed_body.dig("current_integrity_alerts", "has_alerts")).to be(false)
  end

  # Round 3 Finding #3: Future effective_at does not override created_at for CPA
  # booking (settlement eligibility still uses effective_at separately).
  it "books adjustments strictly by created_at even when effective_at is in a future month" do
    org = create(:organization)
    event = create(:event, organization: org)
    BalanceAdjustment.create!(
      organization: org, event: event, kind: "manual_credit", amount_cents: 3_000,
      currency: "usd", status: :posted, reason: "Future-effective credit recorded in Oct",
      created_at: october_start_utc + 15.days,
      effective_at: november_start_utc + 10.days
    )

    oct = fetch_csv(year: 2026, month: 10).first.to_h
    expect(oct).to include(
      "other_adjustments" => "30.00",
      "closing_custodial_liability" => "30.00",
      "prior_period_note" => ""
    )

    nov = fetch_csv(year: 2026, month: 11).first.to_h
    expect(nov).to include(
      "opening_custodial_liability" => "30.00",
      "other_adjustments" => "0.00",
      "closing_custodial_liability" => "30.00"
    )
  end

  # Round 3 Finding #4 + auditless dispute alert: prior-period labels for
  # November chargebacks on October disputes and backdated bridge adjustments,
  # plus auditless/closed_at-less lost disputes kept out of closed months and
  # surfaced in current_integrity_alerts.
  it "labels November chargebacks for October disputes and backdated bridge adjustments, and isolates auditless lost disputes in current_integrity_alerts" do
    org = create(:organization)
    event = create(:event, organization: org)
    stripe_order, _item, capture = captured_order(
      event: event, at: october_start_utc + 1.day, subtotal: 10_000, fee: 600
    )
    clover_order, = captured_order(
      event: event, at: october_start_utc + 2.days, subtotal: 4_000, fee: 0,
      provider: "boh_clover", environment: nil, payment_method: "door_card"
    )

    # Open dispute in October
    dispute = Dispute.create!(
      order: stripe_order, payment: capture, provider: "stripe", provider_dispute_id: "dp_oct_lost_nov",
      amount_cents: 2_000, currency: "usd", status: :open,
      opened_at: october_start_utc + 5.days, closed_at: nil
    )
    # Second open dispute in October that will later be corrupted to lost WITHOUT audit or closed_at
    auditless_dispute = Dispute.create!(
      order: stripe_order, payment: capture, provider: "stripe", provider_dispute_id: "dp_oct_auditless",
      amount_cents: 1_500, currency: "usd", status: :open,
      created_at: october_start_utc + 6.days, opened_at: october_start_utc + 6.days, closed_at: nil
    )

    fetch_csv(year: 2026, month: 10)
    oct_body_before = response.body.dup

    # In November:
    # 1. October dispute is lost with closed_at + dispute.lost audit
    travel_to(november_start_utc + 4.days) do
      dispute.update!(status: :lost, closed_at: Time.current)
      AuditLogger.record!(action: "dispute.lost", auditable: dispute, organization: org, event: event,
        after_data: { status: "lost" })
    end
    # 2. Backdated Clover-linked bridge adjustment recorded in November with effective_at in October
    BalanceAdjustment.create!(
      organization: org, event: event, order: clover_order,
      kind: "manual_debit", amount_cents: -500, currency: "usd", status: :posted,
      reason: "Backdated Clover terminal adjustment",
      created_at: november_start_utc + 5.days, effective_at: october_start_utc + 20.days
    )
    # 3. Auditless dispute flipped to lost WITHOUT closed_at or dispute.lost audit
    auditless_dispute.update_columns(status: Dispute.statuses.fetch("lost"), closed_at: nil,
      updated_at: november_start_utc + 6.days)

    # Regenerating October MUST stay byte-identical (neither dispute nor bridge adjustment leaks back)!
    fetch_csv(year: 2026, month: 10)
    expect(response.body).to eq(oct_body_before)

    # November carries BOTH prior-period labels cleanly
    nov = fetch_csv(year: 2026, month: 11).first.to_h
    expect(nov).to include(
      "chargebacks" => "20.00",
      "non_custodial_settlement_bridge" => "-5.00"
    )
    expect(nov["prior_period_note"]).to include("Chargeback relates to Oct 2026")
    expect(nov["prior_period_note"]).to include("Bridge adjustment relates to Oct 2026")

    # Auditless lost dispute appears in current_integrity_alerts (outside closed-month CSV)
    get json_path, params: { year: 2026, month: 11 }, headers: auth_headers(admin)
    alerts = response.parsed_body["current_integrity_alerts"]
    expect(alerts).to include(
      "has_alerts" => true,
      "auditless_lost_disputes_total_cents" => 1_500
    )
    expect(alerts["summary"]).to include("Lost dispute(s) missing dispute.lost audit and closed_at timestamp ($15.00)")
  end

  # Follow-up #1 (CodeRabbit r4680402368): a redacted October paid audit must NOT
  # be misread as a reversal when an auditless reversal happens in November.
  it "does not misread a lone redacted October paid audit as a reversal after an auditless November reversal" do
    org = create(:organization)
    event = create(:event, organization: org)
    captured_order(event: event, at: october_start_utc + 1.day, subtotal: 10_000, fee: 600)
    settlement = create(:settlement, event: event, organization: org)
    account = create(:connected_account, organization: org, provider: "manual", with_readiness_approval: false)
    payout = create(:payout,
      connected_account: account, settlement: settlement, event: event, organization: org,
      provider: "manual", status: :processing, created_at: october_start_utc + 2.days,
      paid_at: nil, amount_cents: 9_000, withheld_cents: 0, carried_withholding_cents: 0)

    # Reconciled as paid in October (writes the single payout.reconciled audit)
    travel_to(october_start_utc + 5.days) do
      PayoutReconciler.call(
        payout: payout,
        actor: admin,
        status: "paid",
        provider_payout_id: "bank-oct-redacted-paid",
        evidence: {
          reference: "bank/paid-oct-only",
          confirmed_at: (october_start_utc + 5.days).iso8601,
          reason: "Wire settled",
          approved_payee_confirmed: true,
          approved_tax_payee_confirmed: true
        }
      )
    end

    # Redact the October paid audit row
    allow(DataRetention).to receive(:ensure_destructive_enabled!)
    AuditLog.where(auditable: payout).find_each { |log| DataRetention.anonymize!(log) }

    fetch_csv(year: 2026, month: 10)
    oct_body_before = response.body.dup

    # In November, payout is reversed WITHOUT writing a reversal audit row
    payout.update_columns(status: Payout.statuses.fetch("reversed"), updated_at: november_start_utc + 3.days)

    # October raw CSV MUST remain byte-identical (paid audit NOT misread as an October reversal!)
    fetch_csv(year: 2026, month: 10)
    expect(response.body).to eq(oct_body_before)

    # Missing reversal audit alert MUST be raised in current_integrity_alerts
    get json_path, params: { year: 2026, month: 11 }, headers: auth_headers(admin)
    alerts = response.parsed_body["current_integrity_alerts"]
    expect(alerts).to include(
      "has_alerts" => true,
      "missing_reversal_audit_total_cents" => 9_000
    )
    expect(alerts["summary"]).to include("Reversed payout(s) missing reversal audit evidence ($90.00)")
  end

  it "keeps closed January byte-identical when a late door-card capture and auto-refund occur in February, and books never-fulfilled captures as refunds owed to buyers by recording month",
    repayment_submitter: :active do
    org = create(:organization)
    profile = create(:organizer_profile, organization: org)
    same_month_event = create(:event, :published, organization: org, organizer_profile: profile,
      online_door_card_enabled: true, max_capacity: 1)
    cross_month_event = create(:event, :published, organization: org, organizer_profile: profile,
      online_door_card_enabled: true, max_capacity: 1)
    tt1 = create(:ticket_type, event: same_month_event, price_cents: 1_200, quantity_available: 1)
    tt2 = create(:ticket_type, event: cross_month_event, price_cents: 1_200, quantity_available: 1)

    jan_reserve = Time.zone.parse("2027-01-31T23:00:00+10:00")
    jan_expire = Time.zone.parse("2027-01-31T23:40:00+10:00")
    feb_capture = Time.zone.parse("2027-02-01T00:30:00+10:00")
    feb_late_capture = Time.zone.parse("2027-02-28T23:00:00+10:00")
    mar_refund = Time.zone.parse("2027-03-01T01:00:00+10:00")

    create_expired_door_order = lambda do |target_event, target_tt, suffix, bearer = "platform"|
      order = nil
      payment = nil
      travel_to(jan_reserve) do
        order = create(:order,
          event: target_event, status: :pending, completed_at: nil, expires_at: jan_reserve + 35.minutes,
          currency: "usd", payment_method: "door_card_link", source: "box_office",
          subtotal_cents: 1_200, discount_cents: 0, service_fee_cents: 160, organizer_fee_cents: 0,
          total_cents: 1_360, processing_fee_bearer_snapshot: bearer)
        item = create(:order_item,
          order: order, ticket_type: target_tt, quantity: 1, unit_price_cents: 1_200,
          subtotal_cents: 1_200, discount_cents: 0, fee_cents: 160, organizer_fee_cents: 0,
          organizer_proceeds_cents: 1_200)
        create(:fee_component, order: order, kind: "platform", estimated: false, amount_cents: 160, created_at: jan_reserve)
        create(:inventory_hold, order: order, order_item: item, ticket_type: target_tt, quantity: 1, expires_at: jan_reserve + 35.minutes)
        payment = create(:payment,
          order: order, provider: "stripe", provider_environment: "live",
          provider_platform_account_id: "acct_LivePlatform",
          stripe_checkout_session_id: "cs_live_Door#{suffix}",
          provider_payment_id: "pi_live_Door#{suffix}",
          amount_cents: 1_360, currency: "usd", status: :pending, succeeded_at: nil, created_at: jan_reserve)
      end
      travel_to(jan_expire) do
        Commerce::OrderLifecycle.expire!(order, provider_expired: true)
        # Sell out the released slot so the late capture cannot fulfill and must auto-refund.
        target_tt.update!(quantity_sold: 1)
      end
      [order.reload, payment.reload]
    end

    order1, payment1 = create_expired_door_order.call(same_month_event, tt1, "SameFeb")
    # Organizer-borne processing on the cross-month order: the organizer never
    # receives this order, so its Stripe fee must not be deducted from them.
    order2, payment2 = create_expired_door_order.call(cross_month_event, tt2, "CrossMar", "organizer")

    # Snapshot closed January BEFORE any February capture arrives
    fetch_csv(year: 2027, month: 1)
    jan_body_before = response.body.dup
    expect(CSV.parse(jan_body_before, headers: true).size).to eq(1) # total row only ($0.00)

    # February 1: late capture for event 1 + automatic refund in the SAME month (February)
    allow(StripeService).to receive(:refund_payment).and_return(
      OpenStruct.new(id: "re_live_SameFeb", status: "succeeded", amount: 1_360, currency: "usd", payment_intent: payment1.provider_payment_id)
    )
    travel_to(feb_capture) do
      Commerce::OrderLifecycle.complete!(order1, payment: payment1, provider_amount_cents: 1_360, provider_currency: "usd", late_completion: true,
        provider_lookup: { provider_object_id: payment1.provider_payment_id, livemode: payment1.provider_environment == "live" })
      expect(order1.reload).to be_expired
      expect(order1.completed_at).to be_nil
      expect(order1.tickets).to be_empty
      expect(payment1.reload).to be_succeeded
      Commerce::LateCaptureRefund.call(payment: payment1)
      expect(order1.reload).to be_refunded
      expect(order1.completed_at).to be_nil
    end

    # February 28: late capture for event 2 (NOT refunded yet in February!)
    travel_to(feb_late_capture) do
      Commerce::OrderLifecycle.complete!(order2, payment: payment2, provider_amount_cents: 1_360, provider_currency: "usd", late_completion: true,
        provider_lookup: { provider_object_id: payment2.provider_payment_id, livemode: payment2.provider_environment == "live" })
      expect(order2.reload).to be_expired
      expect(order2.completed_at).to be_nil
      expect(payment2.reload).to be_succeeded
      create(:fee_component, order: order2, kind: "processing", estimated: false, amount_cents: 69, created_at: feb_late_capture)
    end

    # Snapshot closed February BEFORE the March 1 refund runs
    fetch_csv(year: 2027, month: 2)
    feb_body_before_mar_refund = response.body.dup

    # Month-end, refund still owed: organizer payable matches the payout statement ($0).
    feb_at_close = CSV.parse(feb_body_before_mar_refund, headers: true)
      .select { |r| r["row_type"] == "event" }.index_by { |r| r["event_id"] }
    [same_month_event, cross_month_event].each do |target_event|
      row = feb_at_close.fetch(target_event.id.to_s)
      calc = Settlements::Calculator.call(target_event).attributes
      cpa_unpaid = BigDecimal(row["closing_custodial_liability"]) - BigDecimal(row["ending_reserve_balance"]) +
        BigDecimal(row["non_custodial_settlement_bridge"])
      expect((cpa_unpaid * 100).to_i).to eq(settlement_unpaid_balance_cents(calc))
      expect(settlement_unpaid_balance_cents(calc)).to eq(0)
      expect(PayoutStatement.call(event: target_event)[:closing][:total_cents]).to eq(0)
    end

    # March 1: auto-refund succeeds for event 2
    allow(StripeService).to receive(:refund_payment).and_return(
      OpenStruct.new(id: "re_live_CrossMar", status: "succeeded", amount: 1_360, currency: "usd", payment_intent: payment2.provider_payment_id)
    )
    travel_to(mar_refund) do
      Commerce::LateCaptureRefund.call(payment: payment2)
      expect(order2.reload).to be_refunded
      expect(order2.completed_at).to be_nil
    end

    # Regenerating closed January MUST stay byte-identical (no $12.00 proceeds or $1.60 fees added)
    fetch_csv(year: 2027, month: 1)
    expect(response.body).to eq(jan_body_before)

    # Regenerating closed February MUST stay byte-identical after the March 1 refund!
    feb_csv = fetch_csv(year: 2027, month: 2)
    expect(response.body).to eq(feb_body_before_mar_refund)

    # Never-fulfilled captures are owed back to the buyer, never to the organizer.
    # The service fee stays in fee revenue until refunded, as in the BPT detail CSV.
    feb_by_event = feb_csv.select { |r| r["row_type"] == "event" }.index_by { |r| r["event_id"] }
    expect(feb_by_event.fetch(same_month_event.id.to_s).to_h).to include(
      "opening_custodial_liability" => "0.00",
      "proceeds_collected" => "0.00",
      "proceeds_refunded" => "0.00",
      "closing_custodial_liability" => "0.00",
      "closing_custodial_payables" => "0.00",
      "opening_buyer_refunds_owed" => "0.00",
      "buyer_refund_captures" => "12.00",
      "buyer_refunds_paid" => "12.00",
      "closing_buyer_refunds_owed" => "0.00",
      "fee_revenue_gross" => "1.60",
      "fee_refunds" => "1.60",
      "fee_revenue_net" => "0.00"
    )
    expect(feb_by_event.fetch(same_month_event.id.to_s)["prior_period_note"]).to include("Late capture relates to Jan 2027")

    # The reviewer's case: captured Feb 28, refund still owed at month-end.
    feb_cross = feb_by_event.fetch(cross_month_event.id.to_s).to_h
    expect(feb_cross).to include(
      "opening_custodial_liability" => "0.00",
      "proceeds_collected" => "0.00",
      "proceeds_refunded" => "0.00",
      "organizer_processing_deducted" => "0.00",
      "closing_custodial_liability" => "0.00",
      "closing_custodial_payables" => "0.00",
      "closing_organizer_deficits" => "0.00",
      "opening_buyer_refunds_owed" => "0.00",
      "buyer_refund_captures" => "12.00",
      "buyer_refunds_paid" => "0.00",
      "closing_buyer_refunds_owed" => "12.00",
      "fee_revenue_gross" => "1.60",
      "fee_refunds" => "0.00",
      "fee_revenue_net" => "1.60",
      "stripe_processing_costs_informational" => "0.69"
    )
    expect(feb_cross["prior_period_note"]).to include("Late capture relates to Jan 2027")
    feb_total = feb_csv.find { |r| r["row_type"] == "total" }.to_h
    expect(feb_total).to include(
      "closing_custodial_payables" => "0.00",
      "buyer_refund_captures" => "24.00",
      "buyer_refunds_paid" => "12.00",
      "closing_buyer_refunds_owed" => "12.00"
    )

    # March books the cross-month auto-refund against the buyer liability.
    mar_csv = fetch_csv(year: 2027, month: 3)
    mar_event = mar_csv.find { |r| r["row_type"] == "event" && r["event_id"] == cross_month_event.id.to_s }.to_h
    expect(mar_event).to include(
      "opening_custodial_liability" => "0.00",
      "proceeds_collected" => "0.00",
      "proceeds_refunded" => "0.00",
      "closing_custodial_liability" => "0.00",
      "opening_buyer_refunds_owed" => "12.00",
      "buyer_refund_captures" => "0.00",
      "buyer_refunds_paid" => "12.00",
      "closing_buyer_refunds_owed" => "0.00",
      "fee_revenue_gross" => "0.00",
      "fee_refunds" => "1.60",
      "fee_revenue_net" => "-1.60"
    )
  end

  it "keeps a legacy completed Stripe order with a null completed_at in organizer custody, not refunds owed to buyers" do
    event = create(:event, :published)
    order, = captured_order(event: event, at: Time.zone.parse("2027-02-10T12:00:00+10:00"), subtotal: 1_200, fee: 160,
      payment_id: "pi_live_LegacyNullCompleted")
    order.update_columns(completed_at: nil, created_at: Time.zone.parse("2027-02-10T12:00:00+10:00"))

    row = fetch_csv(year: 2027, month: 2).find { |r| r["row_type"] == "event" }.to_h
    expect(row).to include(
      "proceeds_collected" => "12.00",
      "closing_custodial_liability" => "12.00",
      "buyer_refund_captures" => "0.00",
      "closing_buyer_refunds_owed" => "0.00"
    )
  end
end

# Follow-up #2 (CodeRabbit r4680406308): non-transactional snapshot isolation
# specs proving REPEATABLE READ READ ONLY runs when no outer transaction is open,
# inherits caller isolation inside an outer transaction, and prevents a concurrent
# mid-report refund commit from producing a negative unallocated refund exception.
RSpec.describe "CpaMonthlyReport snapshot isolation", :non_transactional do
  self.use_transactional_tests = false

  let(:october_start_utc) { Time.utc(2026, 9, 30, 14, 0, 0) }

  before do
    raise "Non-transactional snapshot specs require test" unless Rails.env.test?

    clean_test_data
  end

  after { clean_test_data }

  it "runs inside a REPEATABLE READ READ ONLY transaction when no transaction is open and inherits caller isolation inside an outer transaction" do
    observed = []
    report = CpaMonthlyReport.new(2026, 10)
    allow(report).to receive(:build_rows).and_wrap_original do |method, *args|
      observed << ActiveRecord::Base.connection.select_rows(
        "SELECT current_setting('transaction_isolation'), current_setting('transaction_read_only')"
      ).first
      method.call(*args)
    end

    expect(ActiveRecord::Base.connection.open_transactions).to eq(0)
    report.report
    expect(observed).to eq([["repeatable read", "on"]])

    # Inside an outer transaction, inherits caller isolation without TransactionIsolationError
    inner_observed = []
    inner_report = CpaMonthlyReport.new(2026, 10)
    allow(inner_report).to receive(:build_rows).and_wrap_original do |method, *args|
      inner_observed << ActiveRecord::Base.connection.select_rows(
        "SELECT current_setting('transaction_isolation'), current_setting('transaction_read_only')"
      ).first
      method.call(*args)
    end
    ActiveRecord::Base.transaction do
      expect(ActiveRecord::Base.connection.open_transactions).to be > 0
      inner_report.report
    end
    expect(inner_observed).to eq([["read committed", "off"]])
  end

  it "prevents a refund committed mid-report on a second connection from producing a negative unallocated refund exception" do
    org = create(:organization)
    event = create(:event, organization: org)
    order = create(:order, :completed,
      event: event, completed_at: october_start_utc + 1.day, created_at: october_start_utc + 1.day,
      currency: "usd", payment_method: "stripe",
      subtotal_cents: 10_000, discount_cents: 0, service_fee_cents: 600, organizer_fee_cents: 0,
      total_cents: 10_600, processing_fee_bearer_snapshot: "platform")
    item = create(:order_item,
      order: order, quantity: 1, unit_price_cents: 10_000, subtotal_cents: 10_000,
      discount_cents: 0, fee_cents: 600, organizer_fee_cents: 0, organizer_proceeds_cents: 10_000)
    capture = create(:payment, :succeeded,
      order: order, provider: "stripe", provider_environment: "live",
      amount_cents: 10_600, currency: "usd", created_at: october_start_utc + 1.day)

    ready_to_commit = Queue.new
    commit_finished = Queue.new

    writer_error = nil
    writer = Thread.new do
      signal = :failed
      ActiveRecord::Base.connection_pool.with_connection do
        next signal = :aborted if ready_to_commit.pop == :abort

        refund = Refund.create!(
          order: order, payment: capture, status: :succeeded,
          amount_cents: 1_000, currency: "usd",
          idempotency_key: "snap-test-refund-#{order.id}",
          succeeded_at: october_start_utc + 5.days, created_at: october_start_utc + 5.days
        )
        RefundItem.create!(
          refund: refund, order_item: item,
          amount_cents: 1_000, organizer_proceeds_cents: 1_000, fee_cents: 0, organizer_fee_cents: 0
        )
        signal = :committed
      end
    rescue StandardError => e
      # Covers failures while checking out the connection too.
      writer_error = e
    ensure
      # Always wake the reader so a writer failure can't hang the suite.
      commit_finished << signal
    end
    writer.report_on_exception = false

    # Pause right after `refunds_total_month` reads Refunds (call #2 to
    # `refunds_in_month`) and BEFORE `allocated_month` reads RefundItems (call #3),
    # letting the second connection commit a new Refund + RefundItem. Under READ
    # COMMITTED, `refunds_total_month` would see $0 while `allocated_month` would
    # see $10 -> -$10 unallocated! Under REPEATABLE READ, both see $0.
    report = CpaMonthlyReport.new(2026, 10)
    calls = 0
    triggered = false
    allow(report).to receive(:refunds_in_month).and_wrap_original do |method, *args|
      calls += 1
      if calls == 3 && !triggered
        triggered = true
        ready_to_commit << :go
        Timeout.timeout(15) { commit_finished.pop }
      end
      method.call(*args)
    end

    result = nil
    begin
      result = report.report
    ensure
      ready_to_commit << :abort unless triggered
      writer.kill unless writer.join(10)
    end
    raise writer_error if writer_error

    expect(triggered).to be(true)
    row = result[:rows].first
    expect(row[:unallocated_refunds_exception_cents]).to eq(0)
    expect(row[:cumulative_unallocated_refunds_exception_cents]).to eq(0)
    expect(row[:reconciliation_exception_flag]).to be(false)
  end

  def clean_test_data
    unless Rails.env.test? && ActiveRecord::Base.connection_db_config.database.end_with?("_test")
      raise "Isolated test database required"
    end

    ActiveRecord::Base.connection.execute(<<~SQL)
      TRUNCATE TABLE audit_logs, audit_write_failures, organizations, users, organizer_profiles, events, site_settings, webhook_events, checkout_attempts
      RESTART IDENTITY CASCADE
    SQL
  end
end

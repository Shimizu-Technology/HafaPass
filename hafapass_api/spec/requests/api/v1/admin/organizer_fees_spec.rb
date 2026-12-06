# frozen_string_literal: true

require "rails_helper"

# Admin → Payouts → Due → Organizer fees, end to end over HTTP with a
# fictional Copa-shaped event, then the organizer's own statement and CSV.
RSpec.describe "Admin organizer fees", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:admin) { create(:user, :admin) }
  let(:admin_headers) { auth_headers(admin) }
  let(:profile) { create(:organizer_profile, :verified) }
  let(:organization) { profile.organization }
  let(:organizer_headers) { auth_headers(profile.user).merge("X-Organization-Id" => organization.id.to_s) }
  let(:event) do
    create(:event, :published, organization: organization, organizer_profile: profile,
      starts_at: guam(2027, 1, 30, 9), ends_at: guam(2027, 1, 30, 18), timezone: "Pacific/Guam")
  end
  let(:card_type) { create(:ticket_type, event: event, name: "Adult", price_cents: 1700, quantity_available: 500) }
  let(:door_type) { create(:ticket_type, event: event, name: "Door", price_cents: 1200, quantity_available: 500) }
  let(:base) { "/api/v1/admin/organizer_fees/#{event.id}" }

  before do
    allow(PayoutGateway).to receive(:submit) do |payout|
      PayoutGateway::Result.new(provider_payout_id: "manual_po_#{payout.id}", status: :processing)
    end
  end

  around do |example|
    travel_to(guam(2027, 1, 30, 12)) { example.run }
  end

  def json
    response.parsed_body
  end

  it "is for administrators only" do
    get base, headers: organizer_headers
    expect(response).to have_http_status(:forbidden)
    post "#{base}/settle", headers: organizer_headers
    expect(response).to have_http_status(:forbidden)
    put "#{base}/agreement", headers: organizer_headers, params: { agreement: { terms_revision: "x" } }
    expect(response).to have_http_status(:forbidden)
    get "/api/v1/admin/organizer_fees/0", headers: admin_headers
    expect(response).to have_http_status(:not_found)
    expect(OrganizerFeeAgreement.count).to eq(0)
  end

  it "records the agreement, settles after the reserve and shows the same figures to finance and the organizer" do
    approved_bank_account!(organization, actor: profile.user, admin: admin)
    3.times { record_door_cash_sale!(event, ticket_type: door_type, user: profile.user, quantity: 4) }
    record_card_sale!(event, ticket_type: card_type, quantity: 40)

    get base, headers: admin_headers
    expect(response).to have_http_status(:ok)
    expect(json).to include("agreement" => nil, "chargeable" => false, "count" => nil,
      "targets" => { "cash_ticket_fee" => 0, "assisted_day" => 0 })

    put "#{base}/agreement", headers: admin_headers, params: { agreement: {
      terms_revision: "copa-2027-terms-2026-12-04", covered_sales_starts_at: "2027-01-01T00:00",
      covered_sales_ends_at: "2027-02-01T00:00", organizer_assent_at: "2026-12-10T09:00",
      organizer_assent_reference: "Reply email from Marianas Open, Dec 10 2026", assisted_days: ["2027-01-30"]
    } }
    expect(response).to have_http_status(:ok), response.body
    expect(json.dig("agreement", "status")).to eq("draft")
    expect(json["chargeable"]).to be(false)

    revision = json.dig("agreement", "revision")
    post "#{base}/activate", headers: admin_headers, params: { approval_reference: "x", reviewed_revision: revision }
    expect(response).to have_http_status(:unprocessable_entity)
    # Activation names the draft revision the approver reviewed.
    post "#{base}/activate", headers: admin_headers, params: { approval_reference: "Leon activation approval, Dec 12 2026" }
    expect(response).to have_http_status(:unprocessable_entity)
    expect(json["error"]).to eq("Reload the agreement and review it before activating")
    post "#{base}/activate", headers: admin_headers,
      params: { approval_reference: "Leon activation approval, Dec 12 2026", reviewed_revision: revision }
    expect(response).to have_http_status(:ok), response.body
    expect(json).to include("chargeable" => true, "targets" => { "cash_ticket_fee" => 600, "assisted_day" => 45_000 })
    expect(json.dig("count", "units")).to eq(12)

    travel_to(guam(2027, 2, 1, 10))
    event.update!(status: :completed)
    post "#{base}/settle", headers: admin_headers
    expect(response).to have_http_status(:unprocessable_entity)
    expect(json["error"]).to include("Hold the chargeback reserve")

    post "/api/v1/admin/payout_schedule/#{event.id}/reserve", headers: admin_headers
    expect(response).to have_http_status(:created), response.body
    get "/api/v1/admin/payout_schedule", headers: admin_headers
    row = json.fetch("transfers").find { |candidate| candidate.dig("event", "id") == event.id }
    expect(row.fetch("organizer_fees")).to include("settle_needed" => true, "due_cents" => 0)

    post "#{base}/settle", headers: admin_headers
    expect(response).to have_http_status(:created), response.body
    expect(json["totals"]).to include("charged_cents" => 45_600, "deducted_cents" => 45_600, "due_cents" => 0)
    expect(json["payout_blocker"]).to be_nil
    deduction = event.balance_adjustments.find_by!(kind: "organizer_fee_deduction")

    delete "/api/v1/admin/balance_adjustments/#{deduction.id}", params: { reason: "Entered twice" }, headers: admin_headers
    expect(response).to have_http_status(:unprocessable_entity)
    expect(deduction.reload).to be_status_posted

    post "/api/v1/admin/payout_schedule/#{event.id}/finalize", headers: admin_headers
    expect(response).to have_http_status(:created), response.body
    expect(json["payable_cents"]).to eq(67_940 - 6794 - 45_600)

    get "/api/v1/organizer/events/#{event.id}/finance/payout_statement", headers: organizer_headers
    expect(response).to have_http_status(:ok), response.body
    statement = json
    expect(statement["reconciles"]).to be(true)
    expect(statement.dig("organizer_fees", "totals")).to include("charged_cents" => 45_600, "deducted_cents" => 45_600)
    expect(statement.dig("organizer_fees", "lines").map { |line| line.slice("key", "units", "charged_cents") }).to eq([
      { "key" => "cash_ticket_fee", "units" => 12, "charged_cents" => 600 },
      { "key" => "assisted_day", "units" => 1, "charged_cents" => 45_000 }
    ])
    expect_statement_to_reconcile(statement, event)

    get "/api/v1/organizer/events/#{event.id}/finance/payout_statement_export", headers: organizer_headers
    expect(response).to have_http_status(:ok)
    expect(response.body).to include("Cash ticket fee (12 × $0.50)", "Event support package (1 × $450.00)",
      "Taken from card proceeds")
  end

  def activate_fees!(assisted_days: ["2027-01-30"])
    OrganizerFees::AgreementManager.save_draft!(event: event, actor: admin, attributes: {
      terms_revision: "copa-2027-terms-2026-12-04", covered_sales_starts_at: "2027-01-01T00:00",
      covered_sales_ends_at: "2027-02-01T00:00", organizer_assent_at: "2026-12-10T09:00",
      organizer_assent_reference: "Reply email from Marianas Open, Dec 10 2026", assisted_days: assisted_days
    })
    OrganizerFees::AgreementManager.activate!(event: event, actor: admin,
      approval_reference: "Leon activation approval, Dec 12 2026")
  end

  it "refuses to reverse a manual debit that a fee collection cites, and answers a reused key with 409" do
    record_card_sale!(event, ticket_type: card_type, quantity: 40)
    debit = organization.balance_adjustments.create!(event: event, kind: "manual_debit", amount_cents: -45_000,
      currency: "usd", status: :posted, reason: "Support package settled by hand", effective_at: Time.current,
      created_by_user: admin)
    activate_fees!
    post "#{base}/collections", headers: admin_headers.merge("Idempotency-Key" => "manual-package-0001"),
      params: { amount_cents: 45_000, reference: "Manual settlement", balance_adjustment_id: debit.id }
    expect(response).to have_http_status(:created), response.body

    delete "/api/v1/admin/balance_adjustments/#{debit.id}", params: { reason: "Entered twice" }, headers: admin_headers
    expect(response).to have_http_status(:unprocessable_entity)
    expect(json["error"]).to include("Organizer fees account for this adjustment")
    expect(debit.reload).to be_status_posted
    expect(BalanceAdjustment.where(reversal_of_id: debit.id)).to be_empty

    post "#{base}/collections", headers: admin_headers.merge("Idempotency-Key" => "manual-package-0001"),
      params: { amount_cents: 45_000, reference: "A different payment" }
    expect(response).to have_http_status(:conflict)
    expect(json["error"]).to eq("Idempotency key was already used for a different request")

    # An uncited manual debit still reverses as before.
    other = organization.balance_adjustments.create!(event: event, kind: "manual_debit", amount_cents: -500,
      currency: "usd", status: :posted, reason: "Unrelated debit", effective_at: Time.current, created_by_user: admin)
    delete "/api/v1/admin/balance_adjustments/#{other.id}", params: { reason: "Entered twice" }, headers: admin_headers
    expect(response).to have_http_status(:created), response.body
  end

  it "keeps an all-cash event with fees to settle, invoice or collect on the Due list, then drops it once paid" do
    2.times { record_door_cash_sale!(event, ticket_type: door_type, user: profile.user, quantity: 4) }
    activate_fees!(assisted_days: [])
    travel_to(guam(2027, 2, 1, 10))
    event.update!(status: :completed)
    due_row = lambda do
      get "/api/v1/admin/payout_schedule", headers: admin_headers
      expect(response).to have_http_status(:ok)
      json.fetch("transfers").find { |candidate| candidate.dig("event", "id") == event.id }
    end
    expect(PayoutSchedule.for(event).next_step).to eq("done")
    expect(due_row.call).to include("next_step" => "settle_organizer_fees",
      "next_step_label" => "Settle or invoice organizer fees", "due_state" => "due")

    post "#{base}/settle", headers: admin_headers
    expect(response).to have_http_status(:created), response.body
    expect(due_row.call.fetch("organizer_fees")).to include("uninvoiced_due_cents" => 400,
      "action_step" => "settle_organizer_fees")

    post "#{base}/invoice", headers: admin_headers, params: { invoice_reference: "INV-2027-002" }
    expect(response).to have_http_status(:created), response.body
    expect(json["invoices"]).to contain_exactly(include("reference" => "INV-2027-002", "open_cents" => 400,
      "due_on" => "2027-02-16"))
    row = due_row.call
    expect(row).to include("next_step" => "collect_organizer_fees", "due_on" => "2027-02-16", "due_state" => "upcoming")
    # Upcoming only before its due date; due (and in "due now") on it; overdue after.
    due_now = lambda do
      get "/api/v1/admin/payout_schedule", headers: admin_headers, params: { filter: "due_now" }
      json.fetch("transfers").find { |candidate| candidate.dig("event", "id") == event.id }
    end
    travel_to(guam(2027, 2, 15, 10))
    expect(due_row.call).to include("due_state" => "upcoming")
    expect(due_now.call).to be_nil
    travel_to(guam(2027, 2, 16, 10))
    expect(due_row.call).to include("due_state" => "due", "overdue_business_days" => 0)
    expect(due_now.call).to include("next_step" => "collect_organizer_fees")
    travel_to(guam(2027, 2, 17, 10))
    expect(due_now.call).to include("due_state" => "overdue")

    post "#{base}/collections", headers: admin_headers.merge("Idempotency-Key" => "invoice-payment-0002"),
      params: { amount_cents: 400, reference: "Check 1043", invoice_reference: "INV-2027-002" }
    expect(response).to have_http_status(:created), response.body
    expect(due_row.call).to be_nil
  end
end

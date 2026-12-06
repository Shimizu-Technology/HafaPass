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

    post "#{base}/activate", headers: admin_headers, params: { approval_reference: "x" }
    expect(response).to have_http_status(:unprocessable_entity)
    post "#{base}/activate", headers: admin_headers, params: { approval_reference: "Leon activation approval, Dec 12 2026" }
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
      "Deducted from card proceeds")
  end
end

# frozen_string_literal: true

require "rails_helper"
require "csv"

# Issue #303 bullet 4: pair a partner purchase with a later refund AND run
# the synthetic over-reversal fixture verifying exact booked balances (0, 700,
# and 600 cents) match identically across organizer JSON report, organizer
# CSV export, and public partner stats lookup.
RSpec.describe "3-surface accounting parity (p1.15)", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:profile) { create(:organizer_profile) }
  let(:organization) { profile.organization }
  let(:owner) { profile.user }
  let(:event) { create(:event, :published, organizer_profile: profile, timezone: "Pacific/Guam") }
  let(:ticket_type) { create(:ticket_type, event: event, price_cents: 10_000, quantity_available: 100) }
  let(:promoter) { create(:promoter, event: event, name: "Parity", code: "PARITY", commission_bps: 1_000) }
  let!(:stats_link) { create(:partner_stats_link, promoter: promoter, event: event) }

  def headers_for(user)
    auth_headers(user).merge("X-Organization-Id" => organization.id.to_s)
  end

  def sale(subtotal:)
    order = create(:order, event: event, status: :completed, completed_at: 1.day.ago,
      subtotal_cents: subtotal, service_fee_cents: 0, total_cents: subtotal)
    ReferralAttribution.create!(order: order, promoter: promoter, code_snapshot: "PARITY", attributed_at: order.created_at)
    create(:order_item, order: order, ticket_type: ticket_type, quantity: 1, unit_price_cents: subtotal, fee_cents: 0)
    create(:ticket, order: order, ticket_type: ticket_type, event: event)
    order
  end

  def earn(order, cents)
    PromoterCommissionEntry.create!(promoter: promoter, order: order, kind: :earned,
      amount_cents: cents, currency: "usd",
      idempotency_key: "spec:earn:#{SecureRandom.hex(4)}", occurred_at: Time.current)
  end

  def reversal(order, cents, refund: nil)
    PromoterCommissionEntry.create!(promoter: promoter, order: order, kind: :refund_reversal,
      amount_cents: -cents, currency: "usd", refund: refund,
      idempotency_key: "spec:rev:#{SecureRandom.hex(4)}", occurred_at: Time.current)
  end

  def credit(order, cents)
    adjustment = PromoterCommissionAdjustment.create!(
      order: order, referral_attribution: ReferralAttribution.find_by!(order: order),
      authorized_by_user: owner, reconciliation_exception: open_exception(order),
      request_key: SecureRandom.hex(16), request_digest: SecureRandom.hex(16),
      approved_reason: "Parity test credit", authorized_credit_cents: cents,
      approved_at: Time.current
    )
    PromoterCommissionEntry.create!(promoter: promoter, order: order, kind: :reversal_credit,
      amount_cents: cents, currency: "usd", commission_adjustment: adjustment,
      authorized_by_user: owner, authorization_reason: "Parity test credit",
      idempotency_key: "spec:credit:#{SecureRandom.hex(4)}", occurred_at: Time.current)
  end

  def open_exception(order)
    ReconciliationException.find_or_create_by!(
      order: order, code: Commerce::CommissionReversalException::CODE,
      status: :open
    ) do |exc|
      exc.details = { promoter_id: promoter.id, excess_cents: 0 }
    end
  end

  def refund_sale(order, cents)
    Refund.create!(order: order, status: :succeeded, amount_cents: cents, currency: "usd",
      provider: "cash", idempotency_key: "cash:#{SecureRandom.hex(4)}",
      succeeded_at: Time.current, reason: "buyer_requested")
  end

  def organizer_json_commission
    get "/api/v1/organizer/events/#{event.id}/partner_sales_report", headers: headers_for(owner)
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body["partners"].find { |r| r["code"] == "PARITY" }.dig("commission", "booked_cents")
  end

  def organizer_csv_commission
    get "/api/v1/organizer/events/#{event.id}/partner_sales_report/export", headers: headers_for(owner)
    expect(response).to have_http_status(:ok), response.body
    csv = CSV.parse(response.body.delete_prefix("\xEF\xBB\xBF"), headers: true)
    row = csv.find { |r| r["Row"] == "Partner total" && r["Code"] == "PARITY" }
    (BigDecimal(row["Booked commission (earned less net reversed)"]) * 100).to_i
  end

  def public_lookup_commission
    post "/api/v1/partner_stats/lookup", params: { credential: stats_link.raw_token }, as: :json
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body.dig("totals", "commission", "booked_cents")
  end

  before { allow(ClerkIdentity).to receive(:verified_email_addresses).and_return([]) }

  context "simple sale with refund" do
    it "shows identical commission on all three surfaces before and after a refund" do
      order = sale(subtotal: 10_000)
      earn(order, 1_000)

      freeze_time do
        expect(organizer_json_commission).to eq(1_000)
        expect(organizer_csv_commission).to eq(1_000)
        expect(public_lookup_commission).to eq(1_000)
      end

      ref = refund_sale(order, 5_000)
      reversal(order, 500, refund: ref)

      freeze_time do
        expect(organizer_json_commission).to eq(500)
        expect(organizer_csv_commission).to eq(500)
        expect(public_lookup_commission).to eq(500)
      end
    end
  end

  context "synthetic over-reversal fixture (Issue #303 cents)" do
    it "matches 0, 700 and 600 cents across organizer JSON, CSV and public lookup" do
      skip "Requires p1.14 promoter_commission_adjustments table (runs after merge)" unless ActiveRecord::Base.connection.table_exists?(:promoter_commission_adjustments)
      order = sale(subtotal: 10_000)
      earn(order, 1_000)

      ref1 = refund_sale(order, 2_000)
      reversal(order, 1_000, refund: ref1)

      freeze_time do
        booked = [organizer_json_commission, organizer_csv_commission, public_lookup_commission]
        expect(booked).to eq([0, 0, 0]), "Step 1 (0 cents): got #{booked}"
      end

      credit(order, 700)

      freeze_time do
        booked = [organizer_json_commission, organizer_csv_commission, public_lookup_commission]
        expect(booked).to eq([700, 700, 700]), "Step 2 (700 cents): got #{booked}"
      end

      ref2 = refund_sale(order, 1_000)
      reversal(order, 100, refund: ref2)

      freeze_time do
        booked = [organizer_json_commission, organizer_csv_commission, public_lookup_commission]
        expect(booked).to eq([600, 600, 600]), "Step 3 (600 cents): got #{booked}"
      end
    end
  end
end

# frozen_string_literal: true

require "rails_helper"

# p1.14. HTTP contract of the finance-authorized commission credit endpoint
# (`POST /api/v1/organizer/events/:event_id/partner_commission_credits`).
RSpec.describe "Organizer partner commission credits", type: :request do
  let(:profile) { create(:organizer_profile) }
  let(:organization) { profile.organization }
  let(:owner) { profile.user }
  let(:event) { create(:event, :published, organizer_profile: profile) }
  let(:ticket_type) { create(:ticket_type, event: event, price_cents: 10_000, quantity_available: 10) }
  let(:promoter) { create(:promoter, event: event, code: "P", commission_bps: 1_000) }
  let(:order) do
    Commerce::OrderCreator.call(event: event,
      line_items: [{ ticket_type_id: ticket_type.id, quantity: 1 }],
      referral_code: promoter.code, buyer_email: "b@x", buyer_name: "B",
      payment_required: false).order.reload
  end

  def member(role)
    create(:organization_membership, organization: organization, user: create(:user), role: role).user
  end

  def headers_for(user)
    auth_headers(user).merge("X-Organization-Id" => organization.id.to_s)
  end

  def seed_excess!
    refund = Refund.create!(order: order, status: :succeeded, amount_cents: 10_000, currency: "usd",
      provider: "cash", idempotency_key: "cash:x", succeeded_at: Time.current, reason: "buyer_requested")
    order.order_items.first.refund_items.create!(refund: refund, quantity: 0, amount_cents: 10_000,
      organizer_proceeds_cents: 10_000, fee_cents: 0, organizer_fee_cents: 0, tax_cents: 0)
    PromoterCommissionEntry.create!(promoter: promoter, order: order, kind: :refund_reversal,
      amount_cents: -1_000, currency: "usd",
      idempotency_key: "commission:refund:#{refund.id}", occurred_at: Time.current, refund_id: refund.id)
    order.referral_attribution.update_columns(commission_bps_snapshot: 0)
  end

  let(:path) { "/api/v1/organizer/events/#{event.id}/partner_commission_credits" }
  let(:body) do
    { order_id: order.id, reason: "approved credit", request_key: "k-1", authorized_cents: 700 }
  end

  before { allow(ClerkIdentity).to receive(:verified_email_addresses).and_return([]) }

  it "posts no-store headers and returns 200 on a successful credit" do
    seed_excess!
    post path, params: body, headers: headers_for(owner), as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(response.headers["Cache-Control"]).to include("no-store")
    expect(response.parsed_body).to include("credit_posted_cents" => 700, "replay" => false)
  end

  it "replays an identical payload with the same request_key" do
    seed_excess!
    post path, params: body, headers: headers_for(owner), as: :json
    post path, params: body, headers: headers_for(owner), as: :json
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body["replay"]).to be(true)
  end

  it "409s a different payload under the same request_key" do
    seed_excess!
    post path, params: body, headers: headers_for(owner), as: :json
    post path, params: body.merge(reason: "different reason"), headers: headers_for(owner), as: :json
    expect(response).to have_http_status(:conflict)
  end

  it "422s a nonsense authorized_cents" do
    seed_excess!
    post path, params: body.merge(authorized_cents: "abc"), headers: headers_for(owner), as: :json
    expect(response).to have_http_status(:unprocessable_entity)
  end

  it "forbids marketing-only staff" do
    seed_excess!
    marketer = member(:marketer)
    post path, params: body, headers: headers_for(marketer), as: :json
    expect(response).to have_http_status(:forbidden)
  end

  it "forbids view-only manager without manage_finance" do
    seed_excess!
    manager = member(:manager)
    post path, params: body, headers: headers_for(manager), as: :json
    expect(response).to have_http_status(:forbidden)
  end

  it "allows a finance member and records the audit log" do
    seed_excess!
    finance = member(:finance)
    post path, params: body, headers: headers_for(finance), as: :json
    expect(response).to have_http_status(:ok)
    expect(AuditLog.where(action: "commission_credit.approved").last.metadata).to include("order_id" => order.id)
  end

  it "404s a cross-org order even for a finance member on the current organization" do
    seed_excess!
    other_profile = create(:organizer_profile)
    other_event = create(:event, :published, organizer_profile: other_profile)
    other_type = create(:ticket_type, event: other_event, price_cents: 1000, quantity_available: 10)
    other_order = Commerce::OrderCreator.call(event: other_event,
      line_items: [{ ticket_type_id: other_type.id, quantity: 1 }],
      buyer_email: "o@x", buyer_name: "O", payment_required: false).order
    post path, params: body.merge(order_id: other_order.id),
      headers: headers_for(owner), as: :json
    expect(response).to have_http_status(:not_found)
  end
end

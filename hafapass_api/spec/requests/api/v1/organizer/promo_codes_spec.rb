require "rails_helper"

RSpec.describe "Organizer promo code discount bounds", type: :request do
  let(:profile) { create(:organizer_profile) }
  let(:event) { create(:event, organizer_profile: profile) }
  let(:path) { "/api/v1/organizer/events/#{event.id}/promo_codes" }
  let(:headers) { auth_headers(profile.user).merge("X-Organization-Id" => profile.organization.id.to_s) }

  it "persists the largest fixed discount and rejects an overflowing create without writing" do
    post path, params: { code: "MAX", discount_type: "fixed", discount_value: 2_147_483_647 }, headers: headers
    expect(response).to have_http_status(:created)
    expect(event.promo_codes.find_by!(code: "MAX").discount_value).to eq(2_147_483_647)

    expect {
      post path, params: { code: "OVER", discount_type: "fixed", discount_value: 2_147_483_648 }, headers: headers
    }.not_to change(PromoCode, :count)
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body.fetch("errors")).to include("Discount value must be less than or equal to 2147483647")
  end

  it "rejects an overflowing edit and retains the saved discount" do
    code = create(:promo_code, event: event, discount_type: "fixed", discount_value: 500)
    patch "#{path}/#{code.id}", params: { discount_value: 2_147_483_648 }, headers: headers
    expect(response).to have_http_status(:unprocessable_entity)
    expect(code.reload.discount_value).to eq(500)
  end

  it "accepts 100 percent and rejects percentages above 100 or fractional points" do
    post path, params: { code: "ALL", discount_type: "percentage", discount_value: 100 }, headers: headers
    expect(response).to have_http_status(:created)
    [101, "5.5"].each do |value|
      post path, params: { code: "INVALID", discount_type: "percentage", discount_value: value }, headers: headers
      expect(response).to have_http_status(:unprocessable_entity)
    end
  end
end

RSpec.describe "Organizer codes v2", type: :request do
  let(:profile) { create(:organizer_profile) }
  let(:event) { create(:event, :published, organizer_profile: profile) }
  let(:path) { "/api/v1/organizer/events/#{event.id}/promo_codes" }
  let(:headers) { auth_headers(profile.user).merge("X-Organization-Id" => profile.organization.id.to_s) }
  let!(:ga) { create(:ticket_type, event: event, name: "=HYPERLINK(\"x\")", price_cents: 2_000) }
  let!(:vip) { create(:ticket_type, event: event, name: "VIP", price_cents: 8_000, visibility: "hidden") }

  it "creates an access code for hidden types with caps and a share link" do
    post path, params: { code: "ambros-vip", kind: "access", discount_type: "fixed", discount_value: "", usage_unit: "tickets",
      max_uses: 40, max_per_buyer: 4, ticket_type_ids: [vip.id] }, headers: headers, as: :json
    expect(response).to have_http_status(:created)
    body = response.parsed_body
    expect(body).to include("code" => "AMBROS-VIP", "kind" => "access", "discount_value" => 0, "usage_unit" => "tickets",
      "max_per_buyer" => 4, "ticket_type_ids" => [vip.id], "ticket_type_names" => ["VIP"])
    expect(body.fetch("share_url")).to end_with("/events/#{event.slug}?code=AMBROS-VIP")
    expect(AuditLog.where(action: "promo_code.created").last.after_data).to include("kind" => "access", "usage_unit" => "tickets")

    post path, params: { code: "EMPTY", kind: "access", discount_type: "fixed", discount_value: 0 }, headers: headers, as: :json
    expect(response.parsed_body.fetch("errors")).to include("Choose at least one ticket type for an access code to unlock")
  end

  it "rescopes a code under the event lock and audits the change" do
    code = create(:promo_code, event: event, code: "ACADEMY")
    patch "#{path}/#{code.id}", params: { ticket_type_ids: [ga.id], discount_scope: "ticket" }, headers: headers, as: :json
    expect(response).to have_http_status(:ok)
    expect(code.reload.scoped_ticket_type_ids).to eq([ga.id])
    expect(code.discount_scope).to eq("ticket")
    expect(AuditLog.where(action: "promo_code.updated", auditable: code).map { |log| log.metadata["changed_fields"] })
      .to include(["ticket_type_ids"])

    patch "#{path}/#{code.id}", params: { ticket_type_ids: [create(:ticket_type).id] }, headers: headers, as: :json
    expect(response).to have_http_status(:bad_request)
    expect(response.parsed_body["error"]).to eq("Choose ticket types from this event")
    expect(code.reload.scoped_ticket_type_ids).to eq([ga.id])

    patch "#{path}/#{code.id}", params: { ticket_type_ids: ["#{ga.id}abc"] }, headers: headers, as: :json
    expect(response).to have_http_status(:bad_request)
    expect(response.parsed_body["error"]).to eq("Ticket types must be listed by ID")
    expect(code.reload.scoped_ticket_type_ids).to eq([ga.id])
  end

  it "generates unique single-use codes and exports them as a spreadsheet-safe CSV" do
    post "#{path}/bulk", params: { count: 25, prefix: "reunion-", length: 6, discount_type: "percentage", discount_value: 15,
      ticket_type_ids: [ga.id] }, headers: headers, as: :json
    expect(response).to have_http_status(:created)
    body = response.parsed_body
    expect(body.fetch("codes").uniq.length).to eq(25)
    expect(body.fetch("codes")).to all(match(/\AREUNION-[A-HJKMNP-Z2-9]{6}\z/))
    batch = event.promo_codes.where(batch_id: body.fetch("batch_id"))
    expect(batch.count).to eq(25)
    expect(batch.pluck(:max_uses, :usage_unit).uniq).to eq([[1, "orders"]])
    expect(PromoCodeTicketType.where(promo_code: batch).count).to eq(25)
    expect(AuditLog.where(action: "promo_code.bulk_generated").sole.metadata).to include("code_count" => 25)
    expect(AuditLog.where(action: "promo_code.created").count).to eq(0)

    get "#{path}/export", params: { batch_id: body.fetch("batch_id") }, headers: headers
    expect(response).to have_http_status(:ok)
    rows = CSV.parse(response.body, headers: true)
    expect(rows.length).to eq(25)
    expect(rows.first["Ticket types"]).to eq("\t=HYPERLINK(\"x\")")
    expect(rows.first["Link"]).to include("/events/#{event.slug}?code=REUNION-")
  end

  it "refuses an oversized batch or prefix without writing" do
    [{ count: 501 }, { count: 2, length: 5 }, { count: 2, prefix: "=SUM(" }].each do |params|
      post "#{path}/bulk", params: params.merge(discount_type: "percentage", discount_value: 10), headers: headers, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
    end
    expect(PromoCode.count).to eq(0)
  end

  it "reports uses, tickets, discount, gross and net per code" do
    code = create(:promo_code, event: event, code: "TEN", discount_type: "fixed", discount_value: 1_000)
    order = create(:order, event: event, promo_code: code, status: :completed, subtotal_cents: 6_000, service_fee_cents: 0, discount_cents: 1_000, total_cents: 5_000)
    create(:order_item, order: order, ticket_type: ga, quantity: 3, unit_price_cents: 2_000, subtotal_cents: 6_000, organizer_proceeds_cents: 5_000)
    create(:order, event: event, promo_code: code, status: :cancelled, subtotal_cents: 2_000, service_fee_cents: 0, discount_cents: 1_000, total_cents: 1_000)

    get path, headers: headers
    report = response.parsed_body.find { |row| row["code"] == "TEN" }.fetch("report")
    expect(report).to eq("uses" => 1, "tickets" => 3, "discount_cents" => 1_000, "gross_cents" => 6_000, "net_cents" => 5_000, "refunded_cents" => 0)

    get "#{path}/export", headers: headers
    row = CSV.parse(response.body, headers: true).find { |line| line["Code"] == "TEN" }
    expect(row.to_h.slice("Orders", "Tickets", "Discount total", "Gross", "Net")).to eq(
      "Orders" => "1", "Tickets" => "3", "Discount total" => "10.00", "Gross" => "60.00", "Net" => "50.00")
  end

  it "exposes ticket type visibility to the editor" do
    patch "/api/v1/organizer/events/#{event.id}/ticket_types/#{ga.id}", params: { visibility: "hidden" }, headers: headers, as: :json
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("visibility")).to eq("hidden")
    expect(AuditLog.where(action: "ticket_type.updated", auditable: ga).last.after_data).to include("visibility" => "hidden")
  end
end

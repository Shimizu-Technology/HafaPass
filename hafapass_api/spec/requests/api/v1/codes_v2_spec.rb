require "rails_helper"

RSpec.describe "Codes v2: hidden ticket types, access codes and scoped promo codes", type: :request do
  let(:event) { create(:event, :published, starts_at: 5.days.from_now) }
  let!(:ga) { create(:ticket_type, event: event, name: "General Admission", price_cents: 2_500, sort_order: 1) }
  let!(:vip) { create(:ticket_type, event: event, name: "Sponsor VIP", price_cents: 10_000, quantity_available: 10, visibility: "hidden", sort_order: 2) }
  let!(:retired) { create(:ticket_type, event: event, name: "Retired Pass", price_cents: 500, visibility: "off", sort_order: 3) }
  let(:headers) { { "Content-Type" => "application/json" } }

  def access_code(code: "VIP", types: [vip], **attributes)
    promo = PromoCode.new({ event: event, code: code, kind: "access", discount_type: "fixed", discount_value: 0 }.merge(attributes))
    types.each { |type| promo.promo_code_ticket_types.build(ticket_type: type) }
    promo.save!
    promo
  end

  def checkout(line_items, email: "buyer@example.com", ip: "203.0.113.10", **params)
    post "/api/v1/orders", params: {
      event_id: event.id, buyer_email: email, buyer_name: "Ana Cruz", terms_accepted: true,
      terms_version: PolicyRegistry.buyer_terms[:version],
      line_items: line_items.map { |type, quantity| { ticket_type_id: type.id, quantity: quantity } }
    }.merge(params).to_json, headers: headers.merge("REMOTE_ADDR" => ip)
  end

  def type_names
    response.parsed_body.fetch("ticket_types").map { |type| type.fetch("name") }
  end

  describe "public event pages" do
    it "never lists hidden or switched-off types, their prices or their questions" do
      create(:registration_question, event: event, prompt: "Sponsor company", ticket_type_ids: [vip.id], scope: :ticket)
      get "/api/v1/events/#{event.slug}"
      expect(response).to have_http_status(:ok)
      expect(type_names).to eq(["General Admission"])
      expect(response.body).not_to include("Sponsor VIP", "Sponsor company", "10000", "Retired Pass")

      get "/api/v1/events"
      expect(response.body).not_to include("Sponsor VIP", "Retired Pass")
    end

    it "keeps an event whose only public type is sold out out of discovery even with hidden stock" do
      ga.update!(quantity_available: 1, quantity_sold: 1)
      get "/api/v1/events"
      expect(response.parsed_body.fetch("events").map { |listed| listed["id"] }).not_to include(event.id)
    end

    it "shows the hidden types a valid access code unlocks, and only on that request" do
      access_code
      get "/api/v1/events/#{event.slug}", params: { code: " vip " }
      expect(response).to have_http_status(:ok)
      expect(type_names).to eq(["General Admission", "Sponsor VIP"])
      expect(response.parsed_body.fetch("applied_code")).to include("code" => "VIP", "valid" => true, "kind" => "access",
        "unlocked_ticket_type_ids" => [vip.id])
      expect(response.parsed_body.fetch("purchasable")).to be(true)

      get "/api/v1/events/#{event.slug}"
      expect(type_names).to eq(["General Admission"])
      expect(response.parsed_body.fetch("accepts_codes")).to be(true)
    end

    it "explains an unknown, expired or used-up code without breaking the page" do
      access_code(max_uses: 1, current_uses: 1)
      access_code(code: "LATE", expires_at: 1.hour.ago, starts_at: 2.days.ago)
      {
        "NOPE" => "This code isn't valid for this event",
        "LATE" => "This code has expired",
        "VIP" => "This code has reached its usage limit"
      }.each do |code, message|
        get "/api/v1/events/#{event.slug}", params: { code: code }
        expect(response).to have_http_status(:ok)
        expect(type_names).to eq(["General Admission"])
        expect(response.parsed_body.fetch("applied_code")).to include("valid" => false, "error" => message)
        expect(response.parsed_body.dig("applied_code", "error_code")).to eq({ "NOPE" => "not_found", "LATE" => "expired", "VIP" => "used_up" }.fetch(code))
      end
    end

    it "does not unlock hidden types with a promo code scoped to them" do
      promo = create(:promo_code, event: event, code: "SPONSOR")
      promo.promo_code_ticket_types.create!(ticket_type: vip)
      get "/api/v1/events/#{event.slug}", params: { code: "SPONSOR" }
      expect(type_names).to eq(["General Admission"])
      expect(response.parsed_body.dig("applied_code", "valid")).to be(true)
    end

    it "refuses a waitlist entry for a hidden type" do
      post "/api/v1/events/#{event.slug}/waitlist", params: { email: "fan@example.com", name: "Fan", ticket_type_id: vip.id }
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("errors")).to eq(["Ticket type not found for this event"])
    end
  end

  describe "checkout" do
    it "treats a hidden type as not found without a code that unlocks it" do
      checkout([[vip, 1]])
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["error"]).to eq("Ticket type #{vip.id} not found for this event")

      promo = create(:promo_code, event: event, code: "SPONSOR")
      promo.promo_code_ticket_types.create!(ticket_type: vip)
      checkout([[vip, 1]], promo_code: "SPONSOR")
      expect(response.parsed_body["error"]).to eq("Ticket type #{vip.id} not found for this event")

      access_code(code: "GAONLY", types: [ga])
      checkout([[vip, 1]], promo_code: "GAONLY")
      expect(response.parsed_body["error"]).to eq("Ticket type #{vip.id} not found for this event")
      expect(Order.count).to eq(0)
    end

    it "sells a hidden type with its access code, counting tickets against the cap" do
      code = access_code(usage_unit: "tickets", max_uses: 3)
      checkout([[vip, 2], [ga, 1]], promo_code: "vip")
      expect(response).to have_http_status(:created)
      order = Order.find(response.parsed_body.fetch("id"))
      expect(order).to be_completed
      expect(order.discount_cents).to eq(0)
      expect(order.promo_redemption).to have_attributes(units: 2, ticket_quantity: 2, status: "finalized")
      expect(code.reload.current_uses).to eq(2)

      checkout([[vip, 2]], promo_code: "VIP", email: "second@example.com", ip: "203.0.113.11")
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["error"]).to eq("Only 1 ticket left with code VIP")

      checkout([[vip, 1]], promo_code: "VIP", email: "second@example.com", ip: "203.0.113.11")
      expect(response).to have_http_status(:created)

      checkout([[vip, 1]], promo_code: "VIP", email: "third@example.com", ip: "203.0.113.12")
      expect(response.parsed_body["error"]).to eq("Code VIP is no longer available: it has reached its usage limit")
    end

    it "caps each buyer by normalized email and by account" do
      access_code(max_per_buyer: 1, max_uses: 50)
      checkout([[vip, 1]], promo_code: "VIP", email: "Fan@Example.com")
      expect(response).to have_http_status(:created)
      checkout([[vip, 1]], promo_code: "VIP", email: "  fan@example.COM ", ip: "203.0.113.99")
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["error"]).to eq("Code VIP allows 1 order per buyer")
    end

    it "refuses an access code outside its window and a switched-off type" do
      access_code(starts_at: 1.day.from_now)
      checkout([[vip, 1]], promo_code: "VIP")
      expect(response.parsed_body["error"]).to eq("Promo code is no longer available")

      # A switched-off type is refused exactly like an unknown id, so its existence doesn't leak.
      checkout([[retired, 1]])
      expect(response.parsed_body["error"]).to eq("Ticket type #{retired.id} not found for this event")
      expect(Order.count).to eq(0)
    end

    it "keeps an existing code's whole-order discount and fee exactly as before" do
      create(:promo_code, event: event, code: "TENOFF", discount_value: 10)
      checkout([[ga, 2]])
      plain = Order.find(response.parsed_body.fetch("id"))
      checkout([[ga, 2]], promo_code: "TENOFF", email: "coded@example.com", ip: "203.0.113.20")
      coded = Order.find(response.parsed_body.fetch("id"))

      expect(coded.discount_cents).to eq(500)
      # The service fee stays on the undiscounted ticket price.
      expect(coded.service_fee_cents).to eq(plain.service_fee_cents)
      expect(coded.total_cents).to eq(plain.total_cents - 500)
      expect(coded.promo_redemption.units).to eq(1)
    end

    it "discounts only the code's ticket types, per ticket when asked" do
      code = create(:promo_code, event: event, code: "ACADEMY", discount_type: "fixed", discount_value: 500, discount_scope: "ticket")
      other = create(:ticket_type, event: event, name: "Spectator", price_cents: 1_000)
      code.promo_code_ticket_types.create!(ticket_type: ga)
      checkout([[ga, 3], [other, 2]], promo_code: "ACADEMY")
      expect(response).to have_http_status(:created)
      order = Order.find(response.parsed_body.fetch("id"))
      expect(order.discount_cents).to eq(1_500)
      expect(order.order_items.to_h { |item| [item.name, item.discount_cents] }).to eq("General Admission" => 1_500, "Spectator" => 0)

      checkout([[other, 1]], promo_code: "ACADEMY", email: "x@example.com", ip: "203.0.113.30")
      expect(response.parsed_body["error"]).to eq("Code ACADEMY does not apply to the selected tickets")
    end
  end

  describe "POST /api/v1/promo_codes/validate" do
    def validate(code, line_items)
      post "/api/v1/promo_codes/validate", params: {
        event_id: event.id, code: code,
        line_items: line_items.map { |type, quantity| { ticket_type_id: type.id, quantity: quantity } }
      }.to_json, headers: headers
      response.parsed_body
    end

    it "previews scoped, per-ticket and access codes from the selected lines" do
      scoped = create(:promo_code, event: event, code: "HALF", discount_value: 50)
      scoped.promo_code_ticket_types.create!(ticket_type: vip)
      access_code(discount_type: "percentage", discount_value: 20, discount_scope: "ticket")

      expect(validate("HALF", [[ga, 1]])).to include("valid" => false, "error" => "This code does not apply to the selected tickets")
      expect(validate("VIP", [[vip, 2], [ga, 1]])).to include("valid" => true, "kind" => "access", "discount_cents" => 4_000,
        "description" => "20% off each ticket", "ticket_type_ids" => [vip.id])
      expect(validate("VIP", [[ga, 1]])).to include("valid" => false)
    end

    it "keeps the subtotal-only preview for an existing whole-order code" do
      create(:promo_code, event: event, code: "OLD", discount_value: 10)
      post "/api/v1/promo_codes/validate", params: { event_id: event.id, code: "old", subtotal_cents: 5_000 }.to_json, headers: headers
      expect(response.parsed_body).to include("valid" => true, "discount_cents" => 500, "description" => "10% off")
    end

    it "omits team entries from code scope, price and ticket usage even if old code links survive" do
      public_team = create(:ticket_type, event: event, price_cents: 15_000)
      hidden_team = create(:ticket_type, event: event, price_cents: 20_000, visibility: "hidden")
      promo = access_code(types: [vip, ga, public_team, hidden_team], discount_type: "percentage",
        discount_value: 20, discount_scope: "ticket", usage_unit: "tickets", max_uses: 2)
      # Simulate existing links after classification while keeping the legacy
      # event itself public. Checkout's authorized write guard stays in force.
      TicketType.where(id: [public_team.id, hidden_team.id]).update_all(kind: "registration")

      expect(validate("VIP", [[hidden_team, 1]])).to eq("valid" => false,
        "error" => "This code does not apply to the selected tickets")
      ordinary = validate("VIP", [[vip, 1], [ga, 1]])
      expect(ordinary).to include("valid" => true, "discount_cents" => 2_500,
        "ticket_type_ids" => [ga.id, vip.id])
      expect(validate(promo.code, [[vip, 1], [ga, 1], [public_team, 1], [hidden_team, 1]])).to eq(ordinary)

      expect {
        checkout([[hidden_team, 1], [ga, 1]], promo_code: promo.code, checkout_key: "a" * 64)
      }.not_to change { [Order.count, InventoryHold.count] }
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to eq("error" => I18n.t("checkout.team_entry_unavailable"),
        "checkout_recovery_required" => false)
    end
  end
end

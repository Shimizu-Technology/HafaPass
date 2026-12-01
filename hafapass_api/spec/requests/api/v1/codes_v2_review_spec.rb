require "rails_helper"

# Codes v2 review fixes: scope that cannot silently widen, hidden and
# switched-off types kept out of seat maps, holds, previews and checkout
# probes, copied code settings, and the code caps and reports.
RSpec.describe "Codes v2 review fixes", type: :request do
  let(:user) { create(:user, :organizer) }
  let(:profile) { create(:organizer_profile, user: user) }
  let(:organization) { profile.organization }
  let(:venue) { create(:venue) }
  let(:event) do
    create(:event, :published, organizer_profile: profile, organization: organization, venue: venue,
      starts_at: 5.days.from_now, max_capacity: 50, timezone: "Pacific/Guam")
  end
  let!(:ga) { create(:ticket_type, event: event, name: "General Admission", price_cents: 2_500, sort_order: 1) }
  let!(:vip) { create(:ticket_type, event: event, name: "Sponsor VIP", price_cents: 10_000, quantity_available: 2, visibility: "hidden", sort_order: 2) }
  let!(:retired) { create(:ticket_type, event: event, name: "Retired Pass", price_cents: 500, visibility: "off", sort_order: 3) }
  let(:headers) { auth_headers(user) }
  let(:json_headers) { { "Content-Type" => "application/json" } }

  def access_code(code: "VIP", types: [vip], **attributes)
    promo = PromoCode.new({ event: event, code: code, kind: "access", discount_type: "fixed", discount_value: 0 }.merge(attributes))
    types.each { |type| promo.promo_code_ticket_types.build(ticket_type: type) }
    promo.save!
    promo
  end

  def checkout(line_items, email: "buyer@example.com", ip: "203.0.113.10", request_headers: {}, **params)
    post "/api/v1/orders", params: {
      event_id: event.id, buyer_email: email, buyer_name: "Ana Cruz", terms_accepted: true,
      terms_version: PolicyRegistry.buyer_terms[:version],
      line_items: line_items.map { |type, quantity| { ticket_type_id: type.id, quantity: quantity } }
    }.merge(params).to_json, headers: json_headers.merge("REMOTE_ADDR" => ip).merge(request_headers)
  end

  describe "deleting a ticket type a code names" do
    it "is refused with the codes to edit, so a scoped code never widens to every type" do
      promo = create(:promo_code, event: event, code: "VIPHALF", discount_value: 50)
      promo.promo_code_ticket_types.create!(ticket_type: vip)
      access_code(code: "SPONSOR")

      delete "/api/v1/organizer/events/#{event.id}/ticket_types/#{vip.id}", headers: headers
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["error"]).to eq("Remove this ticket type from codes SPONSOR, VIPHALF before deleting it")
      expect(vip.reload).to be_persisted
      expect(promo.reload.scoped_ticket_type_ids).to eq([vip.id])
      expect(promo.applies_to?(ga.id)).to be(false)

      delete "/api/v1/organizer/events/#{event.id}/ticket_types/#{retired.id}", headers: headers
      expect(response).to have_http_status(:no_content)
    end

    it "keeps every child row when a delete is refused, whichever check refuses it" do
      vip_tier = create(:pricing_tier, ticket_type: vip, tier_type: :quantity_based, quantity_limit: 1, price_cents: 9_000, position: 0)
      access_code(code: "SPONSOR")
      delete "/api/v1/organizer/events/#{event.id}/ticket_types/#{vip.id}", headers: headers
      expect(response).to have_http_status(:unprocessable_content)
      expect(PricingTier.exists?(vip_tier.id)).to be(true)

      # A restrict_with_error association declared after pricing tiers.
      ga_tier = create(:pricing_tier, ticket_type: ga, tier_type: :quantity_based, quantity_limit: 1, price_cents: 2_000, position: 0)
      entry = create(:waitlist_entry, event: event, ticket_type: ga, email: "wait@example.com", quantity: 1)
      create(:waitlist_offer, waitlist_entry: entry, event: event, ticket_type: ga, quantity: 1, unit_price_cents: 2_500)
      delete "/api/v1/organizer/events/#{event.id}/ticket_types/#{ga.id}", headers: headers
      expect(response).to have_http_status(:unprocessable_content)
      expect(ga.reload).to be_persisted
      expect(PricingTier.exists?(ga_tier.id)).to be(true)
    end

    it "still deletes a draft event whose codes name its ticket types" do
      draft = create(:event, organizer_profile: profile, organization: organization)
      type = create(:ticket_type, event: draft, visibility: "hidden")
      code = PromoCode.new(event: draft, code: "EARLY", kind: "access", discount_value: 0)
      code.promo_code_ticket_types.build(ticket_type: type)
      code.save!

      expect(draft.destroy).to be_truthy
      expect(TicketType.exists?(type.id)).to be(false)
      expect(PromoCode.exists?(code.id)).to be(false)
    end

    it "never applies an access code to a type it does not name, even with no types left" do
      code = access_code(discount_value: 10, discount_type: "percentage")
      code.promo_code_ticket_types.delete_all
      code = PromoCode.find(code.id)
      expect(code.applies_to?(ga.id)).to be(false)
      expect(code.line_discounts([{ ticket_type_id: ga.id, unit_price_cents: 2_500, quantity: 1 }])).to eq([0])
    end
  end

  describe "assigned seating with hidden and switched-off types" do
    def activate_seating
      post "/api/v1/organizer/venue_layouts", headers: headers, params: {
        venue_id: venue.id, name: "Hall", publish: true,
        price_zones: [{ name: "Main", code: "MAIN", color: "#2563EB" }, { name: "Sponsor", code: "SPON", color: "#DC2626" },
          { name: "Old", code: "OLD", color: "#6B7280" }],
        sections: [{ name: "Floor", code: "FLR", rows: [{ label: "A", seats: [
          { label: "1", position: 1, price_zone_code: "MAIN" },
          { label: "2", position: 2, price_zone_code: "SPON" },
          { label: "3", position: 3, price_zone_code: "OLD" }
        ] }] }]
      }
      zones = response.parsed_body.fetch("price_zones").to_h { |zone| [zone.fetch("code"), zone.fetch("id")] }
      post "/api/v1/organizer/events/#{event.id}/seating", headers: headers, params: {
        venue_layout_id: response.parsed_body.fetch("id"),
        zone_ticket_types: { zones["MAIN"] => ga.id, zones["SPON"] => vip.id, zones["OLD"] => retired.id }
      }
      expect(response).to have_http_status(:created)
      response.parsed_body.dig("sections", 0, "rows", 0, "seats").to_h { |seat| [seat.fetch("label"), seat.fetch("id")] }
    end

    def map_seats(**params)
      get "/api/v1/events/#{event.slug}/seating", params: params, headers: params[:source] ? headers : {}
      expect(response).to have_http_status(:ok)
      response.parsed_body.dig("sections", 0, "rows", 0, "seats").index_by { |seat| seat.fetch("label") }
    end

    it "shows a hidden type's seats only with an unlocking code and never sells a switched-off type's seats" do
      seats = activate_seating
      access_code

      public_map = map_seats
      expect(public_map["1"]).to include("status" => "available", "ticket_type_id" => ga.id)
      expect(public_map["2"]).to include("status" => "unavailable", "ticket_type_id" => nil, "price_cents" => nil, "ticket_type_name" => nil)
      expect(public_map["3"]).to include("status" => "unavailable")
      expect(response.body).not_to include("Sponsor VIP", "10000", "Sponsor\"")

      paused = access_code(code: "PAUSED", active: false)
      expect(map_seats(code: paused.code)["2"]).to include("status" => "unavailable", "ticket_type_id" => nil)
      expect(map_seats(code: "vip")["2"]).to include("status" => "available", "ticket_type_id" => vip.id, "price_cents" => 10_000)

      post "/api/v1/events/#{event.slug}/seat_holds", params: { event_seat_ids: [seats["2"]] }
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["error"]).to eq("One or more seats are not part of this event")

      post "/api/v1/events/#{event.slug}/seat_holds", params: { event_seat_ids: [seats["3"]], code: "VIP" }
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["error"]).to eq("One or more selected seats are not on sale right now")

      post "/api/v1/events/#{event.slug}/seat_holds", params: { event_seat_ids: [seats["2"]], code: "vip" }
      expect(response).to have_http_status(:created)
      expect(response.parsed_body.fetch("event_seats").first).to include("ticket_type_id" => vip.id)
    end

    it "lets box office staff see and hold a hidden type's seats without a code, but not a switched-off type's" do
      seats = activate_seating

      staff_map = map_seats(source: "box_office")
      expect(staff_map["2"]).to include("status" => "available", "ticket_type_id" => vip.id)
      expect(staff_map["3"]).to include("status" => "unavailable")

      post "/api/v1/events/#{event.slug}/seat_holds", headers: headers,
        params: { event_seat_ids: [seats["2"]], source: "box_office" }
      expect(response).to have_http_status(:created)

      post "/api/v1/events/#{event.slug}/seat_holds", headers: headers,
        params: { event_seat_ids: [seats["3"]], source: "box_office" }
      expect(response).to have_http_status(:unprocessable_content)
    end
  end

  describe "copying an event" do
    it "keeps every code setting, its copied ticket types, and the types' visibility, and skips generated codes" do
      scoped = create(:promo_code, event: event, code: "ACADEMY", discount_type: "fixed", discount_value: 500,
        discount_scope: "ticket", usage_unit: "tickets", max_uses: 40, max_per_buyer: 4)
      scoped.promo_code_ticket_types.create!(ticket_type: ga)
      access_code(max_per_buyer: 2)
      access_code(code: "SINGLE-ABC123", max_uses: 1, batch_id: SecureRandom.uuid)

      post "/api/v1/organizer/events/#{event.id}/clone", headers: headers
      expect(response).to have_http_status(:created)
      copy = Event.find(response.parsed_body.fetch("id"))
      expect(response.parsed_body.fetch("warnings")).to include("generated_codes_not_copied")

      types = copy.ticket_types.index_by(&:name)
      expect(types.transform_values(&:visibility)).to eq("General Admission" => "public", "Sponsor VIP" => "hidden", "Retired Pass" => "off")
      codes = copy.promo_codes.includes(:promo_code_ticket_types).index_by(&:code)
      expect(codes.keys).to contain_exactly("ACADEMY", "VIP")
      expect(codes["ACADEMY"]).to have_attributes(kind: "promo", discount_scope: "ticket", usage_unit: "tickets", max_uses: 40,
        max_per_buyer: 4, active: false, current_uses: 0)
      expect(codes["ACADEMY"].scoped_ticket_type_ids).to eq([types["General Admission"].id])
      expect(codes["VIP"]).to have_attributes(kind: "access", discount_value: 0, max_per_buyer: 2, active: false)
      expect(codes["VIP"].scoped_ticket_type_ids).to eq([types["Sponsor VIP"].id])
    end

    it "copies access codes into each occurrence of a bulk clone" do
      access_code
      series = create(:event_series, organization: organization, name: "Season")
      post "/api/v1/organizer/events/#{event.id}/bulk_clone", headers: headers.merge("X-Organization-Id" => organization.id.to_s),
        params: { event_series_id: series.id, series_role: "regular_night", occurrences: [
          { title: "Night A", starts_at: "2027-01-10T18:00", ends_at: "2027-01-10T22:00" },
          { title: "Night B", starts_at: "2027-01-17T18:00", ends_at: "2027-01-17T22:00" }
        ] }
      expect(response).to have_http_status(:created)
      Event.where(title: ["Night A", "Night B"]).find_each do |night|
        code = night.promo_codes.sole
        expect(code).to have_attributes(code: "VIP", kind: "access", active: false)
        expect(code.ticket_types.map { |type| [type.event_id, type.visibility] }).to eq([[night.id, "hidden"]])
      end
    end
  end

  describe "checkout with a code that cannot unlock" do
    it "never reveals a hidden type's stock, limits or sale window through a paused, future or used-up code" do
      vip.update!(quantity_sold: 2)
      { "PAUSED" => { active: false }, "SOON" => { starts_at: 1.day.from_now },
        "GONE" => { max_uses: 1, current_uses: 1 } }.each do |code, settings|
        access_code(code: code, **settings)
        checkout([[vip, 5]], promo_code: code, ip: "203.0.113.#{code.length}")
        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body["error"]).not_to include("Sponsor VIP", "tickets available", "Maximum", "on sale")
        expect(response.parsed_body["error"]).to eq(code == "GONE" ? "Code GONE is no longer available: it has reached its usage limit" :
          "Promo code is no longer available")
      end

      checkout([[vip, 5]], promo_code: "NOSUCH", ip: "203.0.113.40")
      expect(response.parsed_body["error"]).to eq("Ticket type #{vip.id} not found for this event")
      checkout([[retired, 1]], ip: "203.0.113.41")
      expect(response.parsed_body["error"]).to eq("Ticket type #{retired.id} not found for this event")
      expect(Order.count).to eq(0)
    end

    it "caps a buyer who used the code as a guest and then signs in" do
      access_code(max_per_buyer: 1, max_uses: 50)
      checkout([[vip, 1]], promo_code: "VIP", email: "Fan@Example.com")
      expect(response).to have_http_status(:created)

      fan = create(:user, email: "fan@example.com")
      checkout([[vip, 1]], promo_code: "VIP", email: "other-address@example.com", ip: "203.0.113.77",
        request_headers: auth_headers(fan))
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["error"]).to eq("Code VIP allows 1 order per buyer")
    end
  end

  describe "POST /api/v1/promo_codes/validate" do
    it "lists only the code's ticket types the buyer can see" do
      mixed = create(:promo_code, event: event, code: "MIXED", discount_value: 10)
      [ga, vip, retired].each { |type| mixed.promo_code_ticket_types.create!(ticket_type: type) }
      access_code(types: [ga, vip, retired], code: "INSIDER")

      [["MIXED", [ga.id]], ["INSIDER", [ga.id, vip.id]]].each do |code, visible|
        post "/api/v1/promo_codes/validate", params: { event_id: event.id, code: code,
          line_items: [{ ticket_type_id: ga.id, quantity: 1 }] }.to_json, headers: json_headers
        expect(response.parsed_body).to include("valid" => true, "ticket_type_ids" => visible)
      end
    end
  end

  describe "organizer code tools" do
    let(:path) { "/api/v1/organizer/events/#{event.id}/promo_codes" }

    it "generates a batch even when the placeholder template code is taken, and reports real setting errors" do
      create(:promo_code, event: event, code: "GALAAAAAAA")
      post "#{path}/bulk", params: { count: 3, prefix: "GALA", length: 6, discount_type: "fixed", discount_value: 500 },
        headers: headers, as: :json
      expect(response).to have_http_status(:created)
      expect(response.parsed_body.fetch("codes").length).to eq(3)

      create(:promo_code, event: event, code: "PROMAAAAAA")
      post "#{path}/bulk", params: { count: 3, prefix: "PROM", length: 6, discount_type: "percentage", discount_value: 150 },
        headers: headers, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("errors")).to eq(["Discount value must be less than or equal to 100"])
    end

    it "generates single-use access codes with no discount" do
      post "#{path}/bulk", params: { count: 2, prefix: "GUEST", length: 6, kind: "access", discount_type: "fixed",
        discount_value: "", ticket_type_ids: [vip.id] }, headers: headers, as: :json
      expect(response).to have_http_status(:created)
      codes = event.promo_codes.where(code: response.parsed_body.fetch("codes"))
      expect(codes.map { |code| [code.kind, code.discount_value, code.max_uses, code.scoped_ticket_type_ids] })
        .to all(eq(["access", 0, 1, [vip.id]]))
    end

    it "refreshes cached event pages when a code is created, paused, or generated" do
      expect { create(:promo_code, event: event, code: "NEWONE") }.to change { PublicEventCache.generation }
      code = event.promo_codes.find_by!(code: "NEWONE")
      expect { code.update!(active: false) }.to change { PublicEventCache.generation }
      expect { code.increment!(:current_uses) }.not_to change { PublicEventCache.generation }
      expect {
        post "#{path}/bulk", params: { count: 1, discount_type: "fixed", discount_value: 100 }, headers: headers, as: :json
      }.to change { PublicEventCache.generation }
    end
  end

  describe "code report money by role" do
    let(:path) { "/api/v1/organizer/events/#{event.id}/promo_codes" }
    let!(:code) { create(:promo_code, event: event, code: "REPORT") }

    before do
      create(:order, event: event, promo_code: code, status: :completed, subtotal_cents: 2_000, discount_cents: 200,
        service_fee_cents: 0, total_cents: 1_800)
    end

    def member_headers(role)
      member = create(:user)
      create(:organization_membership, organization: organization, user: member, role: role)
      auth_headers(member).merge("X-Organization-Id" => organization.id.to_s)
    end

    it "shows marketing-only members the counts but no sales totals, in the list, one code and the CSV" do
      headers = member_headers(:marketer)
      get path, headers: headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.sole.fetch("report")).to eq("uses" => 1, "tickets" => 0)

      get "#{path}/#{code.id}", headers: headers
      expect(response.parsed_body.fetch("report")).to eq("uses" => 1, "tickets" => 0)

      get "#{path}/export", headers: headers
      expect(response).to have_http_status(:ok)
      rows = CSV.parse(response.body.delete_prefix("\uFEFF"))
      expect(rows.first).to include("Orders", "Tickets")
      expect(rows.first).not_to include("Discount total", "Gross", "Net", "Refunded")
      expect(rows.first.length).to eq(rows.second.length)
      expect(rows.second).not_to include("20.00", "18.00", "2.00")
    end

    it "shows members who can also view finances (managers) the sales totals" do
      headers = member_headers(:manager)
      get path, headers: headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.sole.fetch("report")).to include("uses" => 1, "discount_cents" => 200, "gross_cents" => 2_000,
        "net_cents" => 1_800, "refunded_cents" => 0)

      get "#{path}/export", headers: headers
      rows = CSV.parse(response.body.delete_prefix("\uFEFF"))
      expect(rows.first).to include("Discount total", "Gross", "Net", "Refunded")
      expect(rows.second.values_at(*%w[Discount\ total Gross Net].map { |column| rows.first.index(column) })).to eq(%w[2.00 20.00 18.00])
    end
  end

  describe "codes made before the 40-character limit" do
    let(:long) { "LEGACY-SPONSOR-CODE-FROM-BEFORE-THE-LIMIT-2026" }
    let!(:legacy) do
      create(:promo_code, event: event, code: "SHORT", discount_value: 10).tap { |promo| promo.update_column(:code, long) }
    end

    it "still saves edits that leave the code alone, but refuses a new or renamed code over the limit" do
      expect(long.length).to be > PromoCode::MAX_CODE_LENGTH
      patch "/api/v1/organizer/events/#{event.id}/promo_codes/#{legacy.id}", params: { max_uses: 25 }, headers: headers, as: :json
      expect(response).to have_http_status(:ok)
      expect(legacy.reload).to have_attributes(code: long, max_uses: 25)

      patch "/api/v1/organizer/events/#{event.id}/promo_codes/#{legacy.id}", params: { code: "#{long}X" }, headers: headers, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("errors")).to include("Code is too long (maximum is 40 characters)")
      expect(build(:promo_code, event: event, code: "N" * 41)).not_to be_valid
    end

    it "resolves for buyers on the event page, in validation and at checkout" do
      get "/api/v1/events/#{event.slug}?code=#{long.downcase}"
      expect(response.parsed_body.fetch("applied_code")).to include("code" => long, "valid" => true)

      post "/api/v1/promo_codes/validate", params: { event_id: event.id, code: long.downcase,
        line_items: [{ ticket_type_id: ga.id, quantity: 1 }] }.to_json, headers: json_headers
      expect(response.parsed_body).to include("valid" => true, "code" => long, "discount_cents" => 250)

      checkout([[ga, 1]], promo_code: long)
      expect(response).to have_http_status(:created)
      expect(Order.last.promo_code).to eq(legacy)
    end
  end

  describe "validate with malformed line items" do
    before { create(:promo_code, event: event, code: "SAVE10", discount_value: 10) }

    [["a string entry", ["x"]], ["a number entry", [5]], ["a list entry", [[1, 2]]],
      ["an object ticket_type_id", [{ ticket_type_id: { id: 1 }, quantity: 1 }]],
      ["a list quantity", [{ ticket_type_id: 1, quantity: [1] }]], ["a fractional quantity", [{ ticket_type_id: 1, quantity: 1.5 }]],
      ["a missing quantity", [{ ticket_type_id: 1 }]], ["an object instead of a list", { ticket_type_id: 1, quantity: 1 }]].each do |label, items|
      it "answers #{label} with 422, not a server error" do
        post "/api/v1/promo_codes/validate", params: { event_id: event.id, code: "SAVE10", line_items: items }.to_json, headers: json_headers
        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body.fetch("error")).to be_present
      end
    end

    it "still accepts digit strings and an empty list" do
      post "/api/v1/promo_codes/validate", params: { event_id: event.id, code: "SAVE10",
        line_items: [{ ticket_type_id: ga.id.to_s, quantity: "2" }] }.to_json, headers: json_headers
      expect(response.parsed_body).to include("valid" => true, "discount_cents" => 500)

      post "/api/v1/promo_codes/validate", params: { event_id: event.id, code: "SAVE10", line_items: [], subtotal_cents: 2_500 }.to_json,
        headers: json_headers
      expect(response).to have_http_status(:ok)
    end
  end

  describe PromoCodeReport do
    it "leaves out test-mode card orders in production" do
      code = create(:promo_code, event: event, code: "REPORT")
      live = create(:order, event: event, promo_code: code, status: :completed, subtotal_cents: 2_000, discount_cents: 200, service_fee_cents: 0, total_cents: 1_800)
      test = create(:order, event: event, promo_code: code, status: :completed, subtotal_cents: 9_000, discount_cents: 900, service_fee_cents: 0, total_cents: 8_100)
      create(:payment, order: live, provider: "stripe", provider_environment: "live", status: :succeeded)
      create(:payment, order: test, provider: "stripe", provider_environment: "test", status: :succeeded)

      expect(PromoCodeReport.for([code]).fetch(code.id)).to include(uses: 2)
      allow(Rails).to receive(:env).and_return(ActiveSupport::EnvironmentInquirer.new("production"))
      expect(PromoCodeReport.for([code]).fetch(code.id)).to include(uses: 1, gross_cents: 2_000, discount_cents: 200)
    end
  end

  describe "waiting room sale window" do
    it "never announces a hidden or switched-off type's earlier sale start" do
      at = Time.current
      ga.update!(sales_start_at: at + 3.hours)
      vip.update!(sales_start_at: at + 1.hour)
      retired.update!(sales_start_at: at + 2.hours)
      queue = CheckoutWaitingRooms::Queue.allocate
      open, opens_at = queue.send(:sale_window, Event.includes(:ticket_types).find(event.id), at)
      expect(open).to be(false)
      expect(opens_at).to be_within(1.second).of(at + 3.hours)
    end
  end
end

# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Partner links and validated visits", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:profile) { create(:organizer_profile) }
  let(:user) { profile.user }
  let(:event) { create(:event, :published, organizer_profile: profile, timezone: "Pacific/Guam") }
  let!(:ticket_type) { create(:ticket_type, event: event, price_cents: 2500, quantity_available: 50) }
  let(:headers) { auth_headers(user) }
  let(:anonymous_id) { "visitor_partner_1234567890" }

  describe "organizer partner links management" do
    around do |example|
      original = ENV["HAFAPASS_LAUNCH_SCOPE"]
      ENV["HAFAPASS_LAUNCH_SCOPE"] = "general_admission"
      example.run
    ensure
      original ? ENV["HAFAPASS_LAUNCH_SCOPE"] = original : ENV.delete("HAFAPASS_LAUNCH_SCOPE")
    end

    it "creates a partner link with optional category and 0% default commission in general admission" do
      post "/api/v1/organizer/events/#{event.id}/promoters",
        params: { name: "Tumon Bay Bar", code: "tumon10", category: "Bar" },
        headers: headers,
        as: :json

      expect(response).to have_http_status(:created), response.body
      body = response.parsed_body
      expect(body).to include(
        "name" => "Tumon Bay Bar",
        "code" => "TUMON10",
        "category" => "bar",
        "commission_bps" => 0,
        "active" => true
      )

      promoter = Promoter.find(body.fetch("id"))
      expect(promoter.category).to eq("bar")
      expect(promoter.commission_bps).to eq(0)

      audit = AuditLog.where(auditable: promoter, action: "promoter.created").last
      expect(audit.after_data).to include("category" => "bar", "event_id" => event.id)

      patch "/api/v1/organizer/events/#{event.id}/promoters/#{promoter.id}",
        params: { category: "gym", commission_bps: 500 },
        headers: headers,
        as: :json
      expect(response).to have_http_status(:ok)
      update_audit = AuditLog.where(auditable: promoter, action: "promoter.updated").last
      expect(update_audit.after_data).to include("category" => "gym", "commission_bps" => 500)

      get "/api/v1/organizer/events/#{event.id}", headers: headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["partner_links_count"]).to eq(1)
    end

    it "allows all approved categories, normalizes blank to nil, and rejects invalid categories" do
      Promoter::CATEGORIES.each_with_index do |category, index|
        post "/api/v1/organizer/events/#{event.id}/promoters",
          params: { name: "Partner #{index}", code: "CAT#{index}", category: category },
          headers: headers,
          as: :json
        expect(response).to have_http_status(:created), response.body
        expect(response.parsed_body["category"]).to eq(category)
      end

      post "/api/v1/organizer/events/#{event.id}/promoters",
        params: { name: "Uncategorized Partner", code: "NOCAT", category: "  " },
        headers: headers,
        as: :json
      expect(response).to have_http_status(:created)
      expect(response.parsed_body["category"]).to be_nil

      post "/api/v1/organizer/events/#{event.id}/promoters",
        params: { name: "Invalid Category", code: "BADCAT", category: "influencer" },
        headers: headers,
        as: :json
      expect(response).to have_http_status(:unprocessable_content)
    end

    it "enforces ordinary organizer manage_marketing permissions in general admission" do
      marketer = create(:user)
      event.organization.organization_memberships.create!(
        user: marketer, role: :marketer, status: :active, accepted_at: Time.current
      )
      finance = create(:user)
      event.organization.organization_memberships.create!(
        user: finance, role: :finance, status: :active, accepted_at: Time.current
      )

      post "/api/v1/organizer/events/#{event.id}/promoters",
        params: { name: "Gym Partner", code: "GYM1", category: "gym" },
        headers: auth_headers(marketer),
        as: :json
      expect(response).to have_http_status(:created)

      post "/api/v1/organizer/events/#{event.id}/promoters",
        params: { name: "Blocked", code: "NOPE" },
        headers: auth_headers(finance),
        as: :json
      expect(response).to have_http_status(:forbidden)
    end
  end

  describe "POST /api/v1/partner_landings" do
    let!(:promoter) { create(:promoter, event: event, code: "TUMON10", category: "bar", commission_bps: 0, active: true) }

    it "validates an active partner on a discoverable event, records one visit per local date, and deduplicates idempotently" do
      # 2026-12-04 13:30 UTC is 2026-12-04 23:30 in Pacific/Guam (+10)
      first_time = Time.utc(2026, 12, 4, 13, 30, 0)
      travel_to(first_time) do
        post "/api/v1/partner_landings",
          params: { event_id: event.id, referral_code: "tumon10", anonymous_id: anonymous_id },
          as: :json

        expect(response).to have_http_status(:created), response.body
        expect(response.headers["Cache-Control"]).to include("no-store")
        expect(response.parsed_body).to eq(
          "valid" => true,
          "event_id" => event.id,
          "event_slug" => event.slug,
          "referral_code" => "TUMON10",
          "event_local_date" => "2026-12-04",
          "recorded" => true
        )

        # Duplicate landing on the same event-local date succeeds idempotently.
        expect do
          post "/api/v1/partner_landings",
            params: { event_id: event.id, referral_code: "TUMON10", anonymous_id: anonymous_id },
            as: :json
        end.not_to change(MarketplaceFunnelEvent, :count)

        expect(response).to have_http_status(:ok)
        expect(response.parsed_body).to include("valid" => true, "recorded" => false, "event_local_date" => "2026-12-04")
      end

      landing = MarketplaceFunnelEvent.where(promoter: promoter).sole
      expect(landing).to be_landing
      expect(landing.event_id).to eq(event.id)
      expect(landing.event_local_date).to eq(Date.new(2026, 12, 4))
      expect(landing.visitor_hash).to eq(Marketplace::VisitorIdentity.hash(anonymous_id))
      expect(landing.visitor_hash).not_to include(anonymous_id)
      expect(landing.distribution_link_id).to be_nil
      expect(landing.event_referral_id).to be_nil

      # 1 hour later: 2026-12-04 14:30 UTC is still Dec 4 UTC, but 2026-12-05 00:30 in Pacific/Guam!
      next_local_day = Time.utc(2026, 12, 4, 14, 30, 0)
      travel_to(next_local_day) do
        expect do
          post "/api/v1/partner_landings",
            params: { event_id: event.id, referral_code: "TUMON10", anonymous_id: anonymous_id },
            as: :json
        end.to change { MarketplaceFunnelEvent.where(promoter: promoter).count }.by(1)

        expect(response).to have_http_status(:created)
        expect(response.parsed_body).to include("valid" => true, "recorded" => true, "event_local_date" => "2026-12-05")
      end
    end

    it "rejects unknown, inactive, cross-event, non-discoverable, and invalid visitor landings without creating rows" do
      other_event = create(:event, :published, organizer_profile: profile)
      create(:ticket_type, event: other_event, price_cents: 1000, quantity_available: 10)
      other_promoter = create(:promoter, event: other_event, code: "OTHER10", active: true)
      paused_promoter = create(:promoter, event: event, code: "PAUSED10", active: false)
      draft_event = create(:event, organizer_profile: profile, status: :draft)
      create(:promoter, event: draft_event, code: "DRAFT10", active: true)

      expect do
        post "/api/v1/partner_landings",
          params: { event_id: event.id, referral_code: "UNKNOWN", anonymous_id: anonymous_id },
          as: :json
        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body["valid"]).to be(false)

        post "/api/v1/partner_landings",
          params: { event_id: event.id, referral_code: paused_promoter.code, anonymous_id: anonymous_id },
          as: :json
        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body["valid"]).to be(false)

        post "/api/v1/partner_landings",
          params: { event_id: event.id, referral_code: other_promoter.code, anonymous_id: anonymous_id },
          as: :json
        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body["valid"]).to be(false)

        post "/api/v1/partner_landings",
          params: { event_id: event.id, referral_code: promoter.code, anonymous_id: "bad" },
          as: :json
        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body["valid"]).to be(false)

        post "/api/v1/partner_landings",
          params: { event_id: draft_event.id, referral_code: "DRAFT10", anonymous_id: anonymous_id },
          as: :json
        expect(response).to have_http_status(:not_found)
        expect(response.parsed_body["valid"]).to be(false)
      end.not_to change(MarketplaceFunnelEvent, :count)
    end

    it "keeps partner landings distinct from platform distribution attribution" do
      dist_link = create(:distribution_link, event: event)

      get "/api/v1/distribution_links/#{dist_link.code}", params: { anonymous_id: anonymous_id }
      expect(response).to have_http_status(:ok)

      post "/api/v1/partner_landings",
        params: { event_id: event.id, referral_code: promoter.code, anonymous_id: anonymous_id },
        as: :json
      expect(response).to have_http_status(:created)

      expect(MarketplaceFunnelEvent.where(distribution_link: dist_link, promoter_id: nil).count).to eq(1)
      expect(MarketplaceFunnelEvent.where(promoter: promoter, distribution_link_id: nil).count).to eq(1)

      combined = MarketplaceFunnelEvent.new(
        event: event,
        promoter: promoter,
        distribution_link: dist_link,
        visitor_hash: Marketplace::VisitorIdentity.hash(anonymous_id),
        stage: :landing,
        event_local_date: Date.current,
        occurred_at: Time.current
      )
      expect(combined).not_to be_valid
    end
  end

  describe "waiting room event_id and independent code/ref checkout behavior" do
    it "exposes event_id in waiting room responses for direct waiting-room referral validation" do
      get "/api/v1/events/#{event.slug}/waiting_room",
        headers: { "X-Waiting-Room-Id" => "a" * 64 }

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include("status" => "disabled", "event_id" => event.id, "slug" => event.slug)
    end

    it "keeps partner attribution independent of promo/access code pricing and access rules" do
      promoter = create(:promoter, event: event, code: "GYM2027", category: "gym", commission_bps: 0, active: true)
      hidden_type = create(:ticket_type, event: event, name: "Hidden VIP", price_cents: 0, quantity_available: 10, visibility: "hidden")
      access_code = event.promo_codes.create!(
        code: "UNLOCKVIP", kind: "access", discount_type: "fixed", discount_value: 0,
        active: true, ticket_types: [hidden_type]
      )
      promo_discount = event.promo_codes.create!(
        code: "SAVE500", kind: "promo", discount_type: "fixed", discount_value: 500, active: true
      )

      # Partner attribution alone does NOT unlock hidden ticket type on public checkout.
      expect do
        post "/api/v1/orders", params: {
          event_id: event.id,
          line_items: [{ ticket_type_id: hidden_type.id, quantity: 1 }],
          buyer_email: "no-access@example.com",
          buyer_name: "No Access",
          referral_code: promoter.code,
          terms_accepted: true,
          terms_version: PolicyRegistry.buyer_terms[:version],
          expected_total_cents: 0
        }, as: :json
      end.not_to change(Order, :count)
      expect(response).to have_http_status(:unprocessable_content)

      # Combining independent ?ref= and ?code= attributes the partner and unlocks the hidden ticket.
      post "/api/v1/orders", params: {
        event_id: event.id,
        line_items: [{ ticket_type_id: hidden_type.id, quantity: 1 }],
        buyer_email: "vip@example.com",
        buyer_name: "VIP Buyer",
        referral_code: promoter.code,
        promo_code: access_code.code,
        terms_accepted: true,
        terms_version: PolicyRegistry.buyer_terms[:version],
        expected_total_cents: 0
      }, as: :json
      expect(response).to have_http_status(:created), response.body
      order = Order.find(response.parsed_body.fetch("id"))
      expect(order.promo_code).to eq(access_code)
      expect(order.referral_attribution.promoter).to eq(promoter)
      expect(order.referral_attribution.code_snapshot).to eq("GYM2027")

      # Partner attribution alone grants no discount; promo code applies independently.
      priced_result = Commerce::OrderCreator.call(
        event: event,
        line_items: [{ ticket_type_id: ticket_type.id, quantity: 1 }],
        buyer_email: "priced@example.com",
        buyer_name: "Priced Buyer",
        referral_code: promoter.code,
        promo_code: promo_discount.code,
        payment_required: false
      )
      expect(priced_result.order.discount_cents).to eq(500)
      expect(priced_result.order.referral_attribution.promoter).to eq(promoter)
    end
  end
end

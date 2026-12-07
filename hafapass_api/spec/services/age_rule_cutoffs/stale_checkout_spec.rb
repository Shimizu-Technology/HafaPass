# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Stale 18+ checkout form after 18+ → 21+ tightening" do
  let(:organizer) { create(:organizer_profile) }
  let(:event) { create(:event, :published, organizer_profile: organizer, age_restriction: :eighteen_plus) }
  let(:ticket_type) { create(:ticket_type, event: event, price_cents: 1000, quantity_available: 100) }

  def with_env(overrides)
    overrides.each { |k, v| allow(ENV).to receive(:[]).with(k).and_return(v) }
    yield
  ensure
    overrides.each_key { |k| allow(ENV).to receive(:[]).with(k).and_call_original }
  end

  it "submitting a stale 18+ scope after tightening to 21+ gets a refresh error" do
    stale_scope = AgeRestrictions::Resolver.resolve_scope(
      event: event,
      ticket_types: [ticket_type]
    )
    expect(stale_scope.first["min_age"]).to eq(18)

    event.update!(age_restriction: :twenty_one_plus)

    current_scope = AgeRestrictions::Resolver.resolve_scope(
      event: event.reload,
      ticket_types: [ticket_type.reload]
    )
    expect(current_scope.first["min_age"]).to eq(21)

    comparable_stale = AgeRestrictions::Resolver.comparable_scope(stale_scope)
    comparable_current = AgeRestrictions::Resolver.comparable_scope(current_scope)

    expect(comparable_stale).not_to eq(comparable_current)
  end

  it "submitting a stale scope after type override tightening detects the drift" do
    stale_scope = AgeRestrictions::Resolver.resolve_scope(
      event: event,
      ticket_types: [ticket_type]
    )
    expect(stale_scope.first["min_age"]).to eq(18)

    ticket_type.update!(age_restriction_override: 2)
    event.increment!(:age_rule_version)

    current_scope = AgeRestrictions::Resolver.resolve_scope(
      event: event.reload,
      ticket_types: [ticket_type.reload]
    )
    expect(current_scope.first["min_age"]).to eq(21)

    comparable_stale = AgeRestrictions::Resolver.comparable_scope(stale_scope)
    comparable_current = AgeRestrictions::Resolver.comparable_scope(current_scope)

    expect(comparable_stale).not_to eq(comparable_current)
  end

  describe "HTTP 422 on stale age confirmation submission", type: :request do
    let(:buyer_terms_version) { PolicyRegistry.buyer_terms[:version] }

    before do
      allow(ENV).to receive(:[]).and_call_original
      SiteSetting.instance.update!(payment_mode: "test")
      allow(EmailService).to receive(:send_order_confirmation_async)
      allow(StripeService).to receive(:create_payment_intent).and_return(
        OpenStruct.new(id: "pi_stale_age_test", client_secret: "pi_stale_age_test_secret",
          allowed_payment_method_types: ["card"], payment_method_types: ["card"])
      )
    end

    it "rejects a stale 18+ checked submission after 18+ → 21+ tightening with HTTP 422 and refresh code" do
      stale_ack = {
        confirmed: true,
        scope: [
          {
            selling_ticket_type_id: ticket_type.id,
            admission_event_id: event.id,
            min_age: 18,
            rule_version: event.age_rule_version,
            disclosure_version: "age-photo-id-v1"
          }
        ]
      }

      event.update!(age_restriction: :twenty_one_plus)
      expect(event.reload.age_rule_version).to be > 1

      stale_key = "a" * 64
      with_env("HAFAPASS_ENFORCE_AGE_ACKNOWLEDGEMENT" => "true") do
        post "/api/v1/orders",
          params: {
            event_id: event.id,
            checkout_key: stale_key,
            buyer_email: "stale@example.com",
            buyer_name: "Stale Buyer",
            line_items: [{ ticket_type_id: ticket_type.id, quantity: 1 }],
            terms_accepted: true,
            terms_version: buyer_terms_version,
            age_acknowledgement: stale_ack
          },
          as: :json

        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body["code"]).to eq("age_confirmation_refresh_required")
      end
    end
  end
end

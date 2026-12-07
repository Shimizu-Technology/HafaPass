require "rails_helper"

RSpec.describe "Api::V1::Orders", type: :request do
  include ActiveSupport::Testing::TimeHelpers
  let(:organizer_profile) { create(:organizer_profile) }
  let(:event) { create(:event, :published, organizer_profile: organizer_profile, starts_at: 5.days.from_now) }
  let!(:ga_ticket) { create(:ticket_type, event: event, name: "General Admission", price_cents: 2500, quantity_available: 100) }
  let!(:vip_ticket) { create(:ticket_type, :vip, event: event, price_cents: 7500, quantity_available: 20) }
  let(:json_headers) { { "Content-Type" => "application/json" } }

  # Helper for sending JSON POST requests
  def post_json(path, params:, headers: {})
    post path, params: params.to_json, headers: json_headers.merge(headers)
  end

  describe "POST /api/v1/orders" do
    let(:valid_params) do
      {
        event_id: event.id,
        buyer_email: "buyer@example.com",
        buyer_name: "Jane Smith",
        buyer_phone: "671-555-0100",
        terms_accepted: true,
        terms_version: PolicyRegistry.buyer_terms[:version],
        line_items: [
          { ticket_type_id: ga_ticket.id, quantity: 2 },
          { ticket_type_id: vip_ticket.id, quantity: 1 }
        ]
      }
    end

    context "with valid params" do
      it "N3: captures IP and bounded user agent before enqueueing checkout consent" do
        expect(CheckoutSubscriptionJob).to receive(:perform_later).with(kind_of(Integer), consent_at: kind_of(String), ip: "203.0.113.24", user_agent: "x" * 500)
        post_json "/api/v1/orders", params: valid_params.merge(platform_opt_in: true),
          headers: { "REMOTE_ADDR" => "203.0.113.24", "HTTP_USER_AGENT" => "x" * 600 }
        expect(response).to have_http_status(:created)
      end

      it "G2: never upgrades the original checkout choice through a recovery replay" do
        keyed = valid_params.merge(checkout_key: SecureRandom.hex(32), platform_opt_in: false)
        expect(CheckoutSubscriptionJob).not_to receive(:perform_later)
        post_json "/api/v1/orders", params: keyed
        expect(response).to have_http_status(:created)
        order = Order.find(response.parsed_body.fetch("id"))
        post_json "/api/v1/orders", params: keyed.merge(platform_opt_in: true)
        expect(response).to have_http_status(:created)
        expect(order.reload.platform_opt_in_at).to be_nil
        expect(PlatformSubscription).not_to receive(:call)
        CheckoutSubscriptionJob.perform_now(order.id, consent_at: Time.current.iso8601(6))
      end

      %w[true false].each do |double_opt_in|
        it "G2: preserves withdrawal across checkout replay with double opt-in #{double_opt_in}" do
          stub_const("ENV", ENV.to_h.merge("EMAIL_DOUBLE_OPT_IN" => double_opt_in))
          allow(EmailService).to receive(:configured?).and_return(false)
          keyed = valid_params.merge(checkout_key: SecureRandom.hex(32), platform_opt_in: true)
          post_json "/api/v1/orders", params: keyed
          expect(response).to have_http_status(:created)
          order = Order.find(response.parsed_body.fetch("id"))
          original_consent = order.platform_opt_in_at
          expect(original_consent).to be_present
          CheckoutSubscriptionJob.perform_now(order.id)
          travel 1.minute do
            EmailPreferences.unsubscribe_platform!(order.buyer_email)
            expect(CheckoutSubscriptionJob).to receive(:perform_later).with(order.id, consent_at: original_consent.iso8601(6), ip: anything, user_agent: anything)
            post_json "/api/v1/orders", params: keyed
            expect(response).to have_http_status(:created)
            expect(order.reload.platform_opt_in_at).to eq(original_consent)
            expect do
              CheckoutSubscriptionJob.perform_now(order.id, consent_at: Time.current.iso8601(6))
            end.not_to change(MessageDelivery.where(template: "platform_confirmation"), :count)
            expect(PlatformSubscriber.find_by!(email: order.buyer_email).status).to eq("unsubscribed")
          end
        end
      end

      it "never fails checkout for an optional platform subscription, including an oversized name" do
        allow(CheckoutSubscriptionJob).to receive(:perform_later).and_raise(ActiveRecord::RecordInvalid)
        post_json "/api/v1/orders", params: valid_params.merge(platform_opt_in: true, buyer_name: "x" * 121)
        expect(response).to have_http_status(:created)
        expect(response.parsed_body["id"]).to be_present
      end

      it "casts checkout marketing choices and preserves each recovery identity" do
        { true => true, "1" => true, false => false, nil => false, "invalid" => false }.each do |choice, expected|
          key = SecureRandom.hex(32)
          params = valid_params.merge(checkout_key: key, buyer_email: "buyer-#{key.first(8)}@example.invalid")
          params[:marketing_opt_in] = choice unless choice.nil?
          post_json "/api/v1/orders", params: params
          expect(response).to have_http_status(:created)
          order = Order.find(response.parsed_body.fetch("id"))
          expect(order.marketing_opt_in).to be(expected)
          digest = order.checkout_request_digest
          expect do
            post_json "/api/v1/orders", params: params
          end.not_to change(Order, :count)
          expect(response).to have_http_status(:created)
          expect(response.parsed_body.fetch("id")).to eq(order.id)
          expect(order.reload.checkout_request_digest).to eq(digest)
        end
      end

      it "keeps recovery identity stable across wrapped params and ignored schema metadata" do
        keyed = valid_params.merge(checkout_key: SecureRandom.hex(32))
        post_json "/api/v1/orders", params: keyed
        expect(response).to have_http_status(:created)
        expect(response.headers["Cache-Control"]).to eq("private, no-store")
        original_id = response.parsed_body["id"]
        expect do
          post_json "/api/v1/orders", params: keyed.merge(order: { buyer_name: "Wrapper changed" },
            schema_metadata: "new unrelated column")
        end.not_to change(Order, :count)
        expect(response).to have_http_status(:created)
        expect(response.parsed_body["id"]).to eq(original_id)
      end

      it "fences a rejected keyed request before allowing a corrected checkout with a new key" do
        key = SecureRandom.hex(32)
        rejected_params = valid_params.merge(checkout_key: key, buyer_name: "")
        expect { post_json "/api/v1/orders", params: rejected_params }.not_to change(Order, :count)
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body["checkout_recovery_required"]).to be(false)
        attempt = CheckoutAttempt.find_by!(checkout_key_digest: Digest::SHA256.hexdigest(key))
        expect(attempt).to be_status_rejected
        expect(attempt.attributes.values).not_to include(key, rejected_params[:buyer_email])
        expect { attempt.update!(request_digest: "a" * 64) }.to raise_error(ActiveRecord::ReadonlyAttributeError)
        expect do
          attempt.update!(status: :processing, lease_token_digest: "b" * 64, lease_expires_at: 1.minute.from_now)
        end.to raise_error(ActiveRecord::RecordInvalid, /Final checkout identity/)

        # An original request arriving after rejection cannot revive this key,
        # and edited buyer details cannot overwrite its binding.
        post_json "/api/v1/orders", params: rejected_params
        expect(response.parsed_body["checkout_recovery_required"]).to be(false)
        post_json "/api/v1/orders", params: valid_params.merge(checkout_key: key)
        expect(response.parsed_body["checkout_recovery_required"]).to be(true)
        expect(event.orders).to be_empty
        post_json "/api/v1/orders", params: valid_params.merge(checkout_key: SecureRandom.hex(32))
        expect(response).to have_http_status(:created)
        expect(event.orders.count).to eq(1)
      end

      it "finalizes a pre-reservation inventory validation rejection without creating a payment" do
        allow(StripeService).to receive(:create_payment_intent)
        post_json "/api/v1/orders", params: valid_params.merge(checkout_key: SecureRandom.hex(32), line_items: [])
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body["checkout_recovery_required"]).to be(false)
        expect(CheckoutAttempt.last).to be_status_rejected
        expect(event.orders).to be_empty
        expect(StripeService).not_to have_received(:create_payment_intent)
      end

      it "keeps an in-flight pre-reservation attempt recoverable rather than declaring there is no order" do
        keyed = valid_params.merge(checkout_key: SecureRandom.hex(32))
        allow(Commerce::OrderCreator).to receive(:call) do |**options|
          # The original request owns the journal but has not reserved yet.
          replay = ActionDispatch::Integration::Session.new(Rails.application)
          replay.post "/api/v1/orders", params: keyed.to_json, headers: json_headers
          expect(replay.response).to have_http_status(:unprocessable_entity)
          expect(replay.response.parsed_body["checkout_recovery_required"]).to be(true)
          expect(options[:checkout_attempt].reload).to be_status_processing
          expect(event.orders).to be_empty
          raise Commerce::OrderCreator::CheckoutError, "Fixture validation rejected"
        end
        post_json "/api/v1/orders", params: keyed
        expect(response.parsed_body["checkout_recovery_required"]).to be(false)
        expect(CheckoutAttempt.last).to be_status_rejected
      end

      it "creates an order with correct totals" do
        post_json "/api/v1/orders", params: valid_params

        expect(response).to have_http_status(:created)
        json = JSON.parse(response.body)

        # subtotal: 2*2500 + 1*7500 = 12500 cents
        expect(json["subtotal_cents"]).to eq(12500)
        # service_fee: (12500 * 0.05).round + (3 * 100) = 625 + 300 = 925 cents
        expect(json["service_fee_cents"]).to eq(925)
        # total: 12500 + 925 = 13425 cents
        expect(json["total_cents"]).to eq(13425)
        expect(json["processing_fee_bearer"]).to eq("platform")
        expect(json["status"]).to eq("completed")
        expect(json["buyer_email"]).to eq("buyer@example.com")
        expect(json["buyer_name"]).to eq("Jane Smith")
      end

      it "creates tickets for each line item" do
        post_json "/api/v1/orders", params: valid_params

        json = JSON.parse(response.body)
        expect(json["tickets"].length).to eq(3)
        expect(json["tickets"].map { |t| t["ticket_type"]["name"] }.sort)
          .to eq(["General Admission", "General Admission", "VIP"])
      end

      it "returns separate display and admission credentials to the creating buyer" do
        post_json "/api/v1/orders", params: valid_params

        json = JSON.parse(response.body)
        credentials = json["tickets"].map { |ticket| ticket["display_credential"] }
        scan_credentials = json["tickets"].map { |ticket| ticket["scan_credential"] }
        expect(credentials.uniq.length).to eq(3)
        expect(credentials).to all(be_present)
        expect(scan_credentials).to all(be_present)
        expect(scan_credentials).not_to match_array(credentials)
        expect(json["tickets"]).to all(satisfy { |ticket| !ticket.key?("qr_code") })
      end

      it "increments quantity_sold on ticket types" do
        post_json "/api/v1/orders", params: valid_params

        expect(ga_ticket.reload.quantity_sold).to eq(2)
        expect(vip_ticket.reload.quantity_sold).to eq(1)
      end

      it "sets attendee info from buyer info" do
        post_json "/api/v1/orders", params: valid_params

        json = JSON.parse(response.body)
        json["tickets"].each do |ticket|
          expect(ticket["attendee_name"]).to eq("Jane Smith")
          expect(ticket).not_to have_key("attendee_email")
        end
      end

      it "sets order to completed with completed_at" do
        post_json "/api/v1/orders", params: valid_params

        json = JSON.parse(response.body)
        expect(json["status"]).to eq("completed")
        expect(json["completed_at"]).not_to be_nil
      end

      it "works without authentication (guest checkout)" do
        post_json "/api/v1/orders", params: valid_params

        expect(response).to have_http_status(:created)
        order = Order.last
        expect(order.user_id).to be_nil
        expect(JSON.parse(response.body)["guest_access_token"]).to be_present
      end

      it "attaches user when authenticated" do
        user = create(:user)
        headers = auth_headers(user)

        post_json "/api/v1/orders", params: valid_params, headers: headers

        expect(response).to have_http_status(:created)
        order = Order.last
        expect(order.user_id).to eq(user.id)
      end
    end

    it "refuses checkout in production until HåfaPass verifies the organizer" do
      allow(Rails.env).to receive(:production?).and_return(true)
      allow(PolicyRegistry).to receive(:production_approved?).and_return(true)
      organizer_profile.update!(verification_status: :pending, verification_requested_at: Time.current)

      post_json "/api/v1/orders", params: valid_params

      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body.fetch("error")).to eq("Event not found")
      expect(Order.count).to eq(0)
    end

    it "allows one independently authorized administrator order on a hidden proof candidate" do
      stub_live_money_provider_ready
      profile = create(:organizer_profile, :payout_ready)
      proof_event = create(:event, :published, organizer_profile: profile, organization: profile.organization,
        title: "[LIVE MONEY TEST] Checkout", max_capacity: 1, live_money_proof_candidate: true)
      proof_ticket = create(:ticket_type, event: proof_event, price_cents: 100,
        quantity_available: 1, max_per_order: 1, max_per_buyer: 1, is_pass: true)
      proof_night = create(:event, :published, organizer_profile: profile, organization: profile.organization,
        title: "[LIVE MONEY TEST] Restricted Night", max_capacity: 1, live_money_proof_candidate: true,
        age_restriction: :twenty_one_plus)
      TicketTypeIncludedEvent.create!(ticket_type: proof_ticket, included_event: proof_night, position: 0)
      create_event_day_rehearsal_approval(event: proof_event)
      buyer = create(:user, :admin)
      authorization = LiveMoneyProofAuthorizations::Manager.request!(
        event: proof_event, buyer_email: "proof-buyer@example.com", max_amount_cents: 300,
        expires_at: 1.hour.from_now, actor: buyer
      )
      LiveMoneyProofAuthorizations::Manager.approve!(authorization: authorization, actor: create(:user, :admin))
      allow(StripeService).to receive(:create_payment_intent).and_return(
        double(id: "pi_live_checkout", client_secret: "pi_live_checkout_secret",
          allowed_payment_method_types: ["card"], payment_method_types: ["card"])
      )

      proof_params = {
        event_id: proof_event.id, buyer_email: "proof-buyer@example.com", buyer_name: "Finance operator",
        terms_accepted: true, terms_version: PolicyRegistry.buyer_terms[:version], live_money_proof: true,
        line_items: [{ ticket_type_id: proof_ticket.id, quantity: 1 }]
      }
      post_json "/api/v1/orders", params: proof_params, headers: auth_headers(buyer)

      expect(response).to have_http_status(:created)
      expect(response.parsed_body).to include("client_secret" => "pi_live_checkout_secret")
      expect(Order.last.payments.sole).to have_attributes(provider_environment: "live", provider_payment_id: "pi_live_checkout")
      expect(Order.last.age_acknowledgement_scope.pluck("admission_event_id")).to eq([proof_night.id])
      expect(authorization.reload).to have_attributes(order_id: Order.last.id, consumed_at: be_present)

      post_json "/api/v1/orders", params: proof_params, headers: auth_headers(buyer)
      expect(response).to have_http_status(:forbidden)
    end

    context "with insufficient inventory" do
      it "returns 422 when quantity exceeds available" do
        params = valid_params.merge(
          line_items: [{ ticket_type_id: ga_ticket.id, quantity: 101 }]
        )

        post_json "/api/v1/orders", params: params

        expect(response).to have_http_status(:unprocessable_entity)
        json = JSON.parse(response.body)
        expect(json["error"]).to include("Only 100 tickets available")
      end

      it "returns 422 when quantity exceeds max_per_order" do
        params = valid_params.merge(
          line_items: [{ ticket_type_id: vip_ticket.id, quantity: 5 }]
        )

        post_json "/api/v1/orders", params: params

        expect(response).to have_http_status(:unprocessable_entity)
        json = JSON.parse(response.body)
        expect(json["error"]).to include("Maximum")
      end

      it "returns 409 before sales start" do
        ga_ticket.update!(sales_start_at: 1.day.from_now)

        post_json "/api/v1/orders", params: valid_params.merge(
          line_items: [{ ticket_type_id: ga_ticket.id, quantity: 1 }]
        )

        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body).to include("code" => "sales_closed", "server_now" => a_string_matching(/Z$/))
        expect(response.parsed_body["error"]).to include("not currently on sale")
      end

      it "returns 409 after sales end" do
        ga_ticket.update!(sales_end_at: 1.minute.ago)

        post_json "/api/v1/orders", params: valid_params.merge(
          line_items: [{ ticket_type_id: ga_ticket.id, quantity: 1 }]
        )

        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body).to include("code" => "sales_closed", "server_now" => a_string_matching(/Z$/))
        expect(response.parsed_body["error"]).to include("not currently on sale")
      end

      it "combines duplicate line items before checking limits" do
        params = valid_params.merge(
          line_items: [
            { ticket_type_id: vip_ticket.id, quantity: 3 },
            { ticket_type_id: vip_ticket.id, quantity: 2 }
          ]
        )

        post_json "/api/v1/orders", params: params

        expect(response).to have_http_status(:unprocessable_entity)
        expect(JSON.parse(response.body)["error"]).to include("Maximum")
        expect(vip_ticket.reload.quantity_sold).to eq(0)
      end

      it "does not create order or tickets on validation failure" do
        params = valid_params.merge(
          line_items: [{ ticket_type_id: ga_ticket.id, quantity: 101 }]
        )

        expect { post_json "/api/v1/orders", params: params }
          .not_to change { [Order.count, Ticket.count] }
      end

      it "does not increment quantity_sold on failure" do
        params = valid_params.merge(
          line_items: [{ ticket_type_id: ga_ticket.id, quantity: 101 }]
        )

        post_json "/api/v1/orders", params: params

        expect(ga_ticket.reload.quantity_sold).to eq(0)
      end
    end

    context "with invalid params" do
      it "rejects checkout without a current buyer-terms acceptance" do
        post_json "/api/v1/orders", params: valid_params.merge(terms_version: "stale-version")

        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body["error"]).to include("current HåfaPass buyer terms")
        expect(event.orders).to be_empty
      end

      it "returns 422 when buyer_email is missing" do
        params = valid_params.merge(buyer_email: nil)

        post_json "/api/v1/orders", params: params

        expect(response).to have_http_status(:unprocessable_entity)
        json = JSON.parse(response.body)
        expect(json["error"]).to include("buyer_email")
      end

      it "returns 422 when buyer_name is missing" do
        params = valid_params.merge(buyer_name: nil)

        post_json "/api/v1/orders", params: params

        expect(response).to have_http_status(:unprocessable_entity)
        json = JSON.parse(response.body)
        expect(json["error"]).to include("buyer_name")
      end

      it "returns 422 when line_items is missing" do
        params = valid_params.except(:line_items)

        post_json "/api/v1/orders", params: params

        expect(response).to have_http_status(:unprocessable_entity)
        json = JSON.parse(response.body)
        expect(json["error"]).to include("line_items")
      end

      it "returns 404 when event not found" do
        params = valid_params.merge(event_id: 99999)

        post_json "/api/v1/orders", params: params

        expect(response).to have_http_status(:not_found)
        json = JSON.parse(response.body)
        expect(json["error"]).to eq("Event not found")
      end

      it "returns 404 for draft events" do
        draft_event = create(:event, organizer_profile: organizer_profile)
        params = valid_params.merge(event_id: draft_event.id)

        post_json "/api/v1/orders", params: params

        expect(response).to have_http_status(:not_found)
      end

      it "returns 422 when ticket_type does not belong to event" do
        other_event = create(:event, :published, organizer_profile: organizer_profile, starts_at: 5.days.from_now)
        other_tt = create(:ticket_type, event: other_event)

        params = valid_params.merge(
          line_items: [{ ticket_type_id: other_tt.id, quantity: 1 }]
        )

        post_json "/api/v1/orders", params: params

        expect(response).to have_http_status(:unprocessable_entity)
        json = JSON.parse(response.body)
        expect(json["error"]).to include("not found for this event")
      end

      it "returns 422 when quantity is zero" do
        params = valid_params.merge(
          line_items: [{ ticket_type_id: ga_ticket.id, quantity: 0 }]
        )

        post_json "/api/v1/orders", params: params

        expect(response).to have_http_status(:unprocessable_entity)
        json = JSON.parse(response.body)
        expect(json["error"]).to include("greater than 0")
      end
    end

    context "with a promo code" do
      let!(:island) { create(:promo_code, event: event, code: "ISLAND", discount_type: "percentage", discount_value: 10) }
      let!(:secret) { create(:promo_code, event: event, code: "STAFFONLY", discount_type: "percentage", discount_value: 100) }

      it "applies the code the buyer typed, using the validate endpoint's normalization" do
        post_json "/api/v1/orders", params: valid_params.merge(promo_code: " island ")

        expect(response).to have_http_status(:created), response.body
        order = Order.find(response.parsed_body.fetch("id"))
        expect(order.promo_code).to eq(island)
        expect(order.discount_cents).to eq(1250)
      end

      it "applies a typed code sent with its matching ID, as current checkout sends both" do
        post_json "/api/v1/orders", params: valid_params.merge(promo_code: "island", promo_code_id: island.id)

        expect(response).to have_http_status(:created), response.body
        expect(Order.find(response.parsed_body.fetch("id")).promo_code).to eq(island)
      end

      it "asks to re-enter the code when an older page sends a blank code with an ID" do
        ["", "  ", nil].each do |blank|
          post_json "/api/v1/orders", params: valid_params.merge(promo_code: blank, promo_code_id: island.id)
          expect(response).to have_http_status(:unprocessable_content)
          expect(response.parsed_body["error"]).to eq("Re-enter your promo code and try again")
        end
        expect(Order.count).to eq(0)
      end

      it "never applies a code selected only by a guessed ID" do
        expect do
          post_json "/api/v1/orders", params: valid_params.merge(promo_code_id: secret.id)
        end.not_to change(Order, :count)

        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body["error"]).to eq("Re-enter your promo code and try again")
      end

      it "rejects a typed code whose ID does not match the one sent with it" do
        expect do
          post_json "/api/v1/orders", params: valid_params.merge(promo_code: "ISLAND", promo_code_id: secret.id)
        end.not_to change(Order, :count)

        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body["error"]).to eq("Promo code is no longer available")
      end

      it "rejects unknown and non-string codes" do
        post_json "/api/v1/orders", params: valid_params.merge(promo_code: "NOPE")
        expect(response).to have_http_status(:unprocessable_content)
        post_json "/api/v1/orders", params: valid_params.merge(promo_code: { code: "ISLAND" })
        expect(response).to have_http_status(:unprocessable_content)
        expect(Order.count).to eq(0)
      end

      it "refuses a paid checkout the promo leaves between 1 and 49 cents, before creating an order" do
        allow(StripeService).to receive(:payment_enabled?).and_return(true)
        event.update!(fee_policy: :organizer_absorbs, buyer_fee_percent: 0)
        create(:promo_code, event: event, code: "NEARLYFREE", discount_type: "fixed", discount_value: 2470)

        expect do
          post_json "/api/v1/orders", params: valid_params.merge(promo_code: "NEARLYFREE",
            line_items: [{ ticket_type_id: ga_ticket.id, quantity: 1 }])
        end.not_to change(Order, :count)
        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body["error"]).to eq(Commerce::OrderCreator::MINIMUM_CHARGE_MESSAGE)
      end

      it "binds the typed code into the checkout recovery identity" do
        key = SecureRandom.hex(32)
        post_json "/api/v1/orders", params: valid_params.merge(checkout_key: key, promo_code: "ISLAND")
        expect(response).to have_http_status(:created)

        expect do
          post_json "/api/v1/orders", params: valid_params.merge(checkout_key: key, promo_code: "STAFFONLY")
        end.not_to change(Order, :count)
        expect(response).to have_http_status(:unprocessable_content)
      end
    end

    context "with public checkout hold limits" do
      def checkout_from(ip, params)
        post "/api/v1/orders", params: params.to_json, headers: json_headers, env: { "REMOTE_ADDR" => ip }
      end

      def with_env(values)
        previous = values.keys.index_with { |key| ENV[key] }
        values.each { |key, value| ENV[key] = value }
        yield
      ensure
        previous.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
      end

      before do
        allow(StripeService).to receive(:payment_enabled?).and_return(true)
        allow(StripeService).to receive(:payment_mode).and_return("test")
        allow(StripeService).to receive(:publishable_key).and_return("pk_test_123")
        allow(StripeService).to receive(:create_payment_intent) do
          OpenStruct.new(id: "pi_#{SecureRandom.hex(6)}", client_secret: "secret_#{SecureRandom.hex(6)}")
        end
        Commerce::OrderCreator.reset_cap_alerts!
        allow(Sentry).to receive(:capture_message)
      end

      let(:one_ga) { valid_params.merge(line_items: [{ ticket_type_id: ga_ticket.id, quantity: 1 }]) }

      it "caps a blank per-order limit at 10 for public checkout" do
        ga_ticket.update!(max_per_order: nil)
        checkout_from("203.0.113.30", valid_params.merge(line_items: [{ ticket_type_id: ga_ticket.id, quantity: 11 }]))
        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body["error"]).to eq("Maximum 10 tickets per order for General Admission")

        checkout_from("203.0.113.30", valid_params.merge(line_items: [{ ticket_type_id: ga_ticket.id, quantity: 10 }]))
        expect(response).to have_http_status(:created), response.body
      end

      it "defaults to 60 live held tickets per network, logging and alerting Sentry once per interval on denial" do
        expect(ENV).not_to have_key("HAFAPASS_MAX_HELD_TICKETS_PER_IP")
        6.times do |index|
          checkout_from("198.51.100.60", valid_params.merge(buyer_email: "held-#{index}@example.com",
            line_items: [{ ticket_type_id: ga_ticket.id, quantity: 10 }]))
          expect(response).to have_http_status(:created), response.body
        end
        allow(Rails.logger).to receive(:warn).and_call_original

        2.times do |index|
          checkout_from("198.51.100.60", one_ga.merge(buyer_email: "over-#{index}@example.com"))
          expect(response).to have_http_status(:unprocessable_content)
          expect(response.parsed_body["error"]).to include("held from your network")
        end

        expect(Rails.logger).to have_received(:warn)
          .with(a_string_including('"event":"checkout_network_cap_denied"', '"cap":"held_tickets_per_ip"', '"limit":60',
            '"counted":60', '"requested":1')).twice
        expect(Sentry).to have_received(:capture_message).with("Checkout network cap denied a buyer",
          hash_including(level: :warning, extra: hash_including(cap: "held_tickets_per_ip", event_id: event.id))).once
      end

      it "gives buyers with different edge client addresses their own allowance behind one proxy address" do
        with_env("HAFAPASS_MAX_HELD_TICKETS_PER_IP" => "3") do
          proxy = { "REMOTE_ADDR" => "10.0.0.5" }
          post "/api/v1/orders", params: valid_params.merge(buyer_email: "cf-a@example.com",
            line_items: [{ ticket_type_id: ga_ticket.id, quantity: 3 }]).to_json,
            headers: json_headers.merge("CF-Connecting-IP" => "203.0.113.70"), env: proxy
          expect(response).to have_http_status(:created), response.body
          expect(Order.last.checkout_ip_digest).to eq(Commerce::CheckoutIpDigest.call("203.0.113.70"))

          post "/api/v1/orders", params: one_ga.merge(buyer_email: "cf-b@example.com").to_json,
            headers: json_headers.merge("CF-Connecting-IP" => "203.0.113.71"), env: proxy
          expect(response).to have_http_status(:created), response.body

          post "/api/v1/orders", params: one_ga.merge(buyer_email: "cf-c@example.com").to_json,
            headers: json_headers.merge("CF-Connecting-IP" => "203.0.113.70"), env: proxy
          expect(response).to have_http_status(:unprocessable_content)
          expect(response.parsed_body["error"]).to include("held from your network")
        end
      end

      it "treats addresses in one IPv6 /64 as one network" do
        with_env("HAFAPASS_MAX_HELD_TICKETS_PER_IP" => "3") do
          post "/api/v1/orders", params: valid_params.merge(buyer_email: "v6-a@example.com",
            line_items: [{ ticket_type_id: ga_ticket.id, quantity: 3 }]).to_json,
            headers: json_headers.merge("CF-Connecting-IP" => "2001:db8:1:2::a")
          expect(response).to have_http_status(:created), response.body
          expect(Order.last.checkout_ip_digest).to eq(Commerce::CheckoutIpDigest.call("2001:db8:1:2::/64"))

          post "/api/v1/orders", params: one_ga.merge(buyer_email: "v6-b@example.com").to_json,
            headers: json_headers.merge("CF-Connecting-IP" => "2001:db8:1:2:ffff::9")
          expect(response).to have_http_status(:unprocessable_content)

          post "/api/v1/orders", params: one_ga.merge(buyer_email: "v6-c@example.com").to_json,
            headers: json_headers.merge("CF-Connecting-IP" => "2001:db8:1:3::a")
          expect(response).to have_http_status(:created)
        end
      end

      it "allows one live unpaid checkout per buyer email and network per event, without blocking same-key recovery" do
        key = SecureRandom.hex(32)
        checkout_from("203.0.113.10", one_ga.merge(checkout_key: key))
        expect(response).to have_http_status(:created), response.body
        first = Order.find(response.parsed_body.fetch("id"))
        expect(first).to be_pending

        expect do
          checkout_from("203.0.113.10", one_ga.merge(buyer_email: "  BUYER@Example.com "))
        end.not_to change(Order, :count)
        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body["error"]).to include("already have a checkout in progress")

        allow(Commerce::PaymentRecovery).to receive(:call) do |order:|
          Commerce::PaymentRecovery::Result.new(order: order, payment_intent: OpenStruct.new(client_secret: "secret"),
            payment_state: "requires_payment_method", publishable_key: "pk_test_123")
        end
        checkout_from("203.0.113.12", one_ga.merge(checkout_key: key))
        expect(response).to have_http_status(:created), response.body
        expect(response.parsed_body["id"]).to eq(first.id)

        other_event = create(:event, :published, organizer_profile: organizer_profile, starts_at: 6.days.from_now)
        other_type = create(:ticket_type, event: other_event, price_cents: 1000, quantity_available: 5)
        checkout_from("203.0.113.10", one_ga.merge(event_id: other_event.id, line_items: [{ ticket_type_id: other_type.id, quantity: 1 }]))
        expect(response).to have_http_status(:created)

        first.update!(expires_at: 1.second.ago)
        checkout_from("203.0.113.13", one_ga)
        expect(response).to have_http_status(:created)
      end

      it "allows the same guest email on a different network" do
        checkout_from("203.0.113.10", one_ga)
        expect(response).to have_http_status(:created)
        checkout_from("203.0.113.11", one_ga)
        expect(response).to have_http_status(:created), response.body
      end

      it "blocks a second live checkout for the same signed-in buyer under another email" do
        user = create(:user)
        signed_in = json_headers.merge(auth_headers(user))
        post "/api/v1/orders", params: one_ga.merge(buyer_email: "first@example.com").to_json, headers: signed_in
        expect(response).to have_http_status(:created), response.body
        expect(Order.last.user).to eq(user)

        post "/api/v1/orders", params: one_ga.merge(buyer_email: "second@example.com").to_json, headers: signed_in
        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body["error"]).to include("already have a checkout in progress")
      end

      it "caps live held tickets per network digest and stores only the digest" do
        with_env("HAFAPASS_MAX_HELD_TICKETS_PER_IP" => "5") do
          checkout_from("198.51.100.7", valid_params.merge(buyer_email: "a@example.com",
            line_items: [{ ticket_type_id: ga_ticket.id, quantity: 3 }]))
          expect(response).to have_http_status(:created), response.body
          order = Order.find(response.parsed_body.fetch("id"))
          expect(order.checkout_ip_digest).to eq(Commerce::CheckoutIpDigest.call("198.51.100.7"))
          expect(order.attributes.values.compact.map(&:to_s)).not_to include("198.51.100.7")

          expect do
            checkout_from("198.51.100.7", valid_params.merge(buyer_email: "b@example.com",
              line_items: [{ ticket_type_id: ga_ticket.id, quantity: 3 }]))
          end.not_to change(Order, :count)
          expect(response).to have_http_status(:unprocessable_content)
          expect(response.parsed_body["error"]).to include("held from your network")

          checkout_from("198.51.100.8", valid_params.merge(buyer_email: "b@example.com",
            line_items: [{ ticket_type_id: ga_ticket.id, quantity: 3 }]))
          expect(response).to have_http_status(:created)

          order.inventory_holds.update_all(expires_at: 1.second.ago)
          checkout_from("198.51.100.7", valid_params.merge(buyer_email: "c@example.com",
            line_items: [{ ticket_type_id: ga_ticket.id, quantity: 3 }]))
          expect(response).to have_http_status(:created)
        end
      end

      it "caps free tickets issued per network digest per event, and a zero cap turns it off" do
        free = create(:ticket_type, :free, event: event, quantity_available: 100)
        free_params = ->(email, quantity) { valid_params.merge(buyer_email: email, line_items: [{ ticket_type_id: free.id, quantity: quantity }]) }
        with_env("HAFAPASS_MAX_FREE_TICKETS_PER_IP" => "3") do
          checkout_from("192.0.2.40", free_params.call("one@example.com", 2))
          expect(response).to have_http_status(:created), response.body
          expect(Order.last).to be_completed

          checkout_from("192.0.2.40", free_params.call("two@example.com", 2))
          expect(response).to have_http_status(:unprocessable_content)
          expect(response.parsed_body["error"]).to include("free ticket limit")

          checkout_from("192.0.2.41", free_params.call("two@example.com", 2))
          expect(response).to have_http_status(:created)
          # Paid orders from the same network do not consume the free allowance.
          checkout_from("192.0.2.40", valid_params.merge(buyer_email: "paid@example.com"))
          expect(response).to have_http_status(:created)
        end
        with_env("HAFAPASS_MAX_FREE_TICKETS_PER_IP" => "0") do
          checkout_from("192.0.2.40", free_params.call("three@example.com", 5))
          expect(response).to have_http_status(:created)
        end
      end

      it "leaves the free ticket cap off by default and, when on, counts only the last hour" do
        free = create(:ticket_type, :free, event: event, quantity_available: 100)
        free_params = ->(email, quantity) { valid_params.merge(buyer_email: email, line_items: [{ ticket_type_id: free.id, quantity: quantity }]) }
        expect(ENV).not_to have_key("HAFAPASS_MAX_FREE_TICKETS_PER_IP")
        3.times do |index|
          checkout_from("192.0.2.50", free_params.call("default-#{index}@example.com", 10))
          expect(response).to have_http_status(:created), response.body
        end

        with_env("HAFAPASS_MAX_FREE_TICKETS_PER_IP" => "3") do
          checkout_from("192.0.2.51", free_params.call("window-1@example.com", 3))
          expect(response).to have_http_status(:created), response.body
          checkout_from("192.0.2.51", free_params.call("window-2@example.com", 1))
          expect(response).to have_http_status(:unprocessable_content)
          expect(response.parsed_body["error"]).to include("free ticket limit")
          expect(Sentry).to have_received(:capture_message).with("Checkout network cap denied a buyer",
            hash_including(extra: hash_including(cap: "free_tickets_per_ip", limit: 3, counted: 3)))

          travel 61.minutes do
            checkout_from("192.0.2.51", free_params.call("window-3@example.com", 3))
            expect(response).to have_http_status(:created), response.body
          end
        end
      end
    end

    context "with Stripe enabled" do
      before do
        allow(StripeService).to receive(:payment_enabled?).and_return(true)
        allow(StripeService).to receive(:payment_mode).and_return("test")
        allow(StripeService).to receive(:publishable_key).and_return("pk_test_123")
        allow(StripeService).to receive(:create_payment_intent).and_return(
          OpenStruct.new(id: "pi_test_123", client_secret: "pi_test_123_secret_abc")
        )
      end

      it "does not expose ticket QR codes before payment completes" do
        post_json "/api/v1/orders", params: valid_params

        expect(response).to have_http_status(:created)
        json = JSON.parse(response.body)
        expect(json["status"]).to eq("pending")
        expect(json["tickets"]).to eq([])
        expect(Order.last.tickets.pluck(:qr_code)).to all(be_nil)
      end
    end
  end

  describe "POST /api/v1/orders/:id/cancel" do
    it "does not reveal an order without buyer authorization" do
      order = create(:order, :pending, event: event)

      post "/api/v1/orders/#{order.id}/cancel"

      expect(response).to have_http_status(:not_found)
    end

    it "rejects a verified token without a Clerk subject instead of raising" do
      order = create(:order, :pending, event: event)
      allow(ClerkAuthenticator).to receive(:verify).with("blank_sub").and_return({
        "sub" => "",
        "email" => "blank@example.com"
      })

      expect do
        post "/api/v1/orders/#{order.id}/cancel", headers: { "Authorization" => "Bearer blank_sub" }
      end.not_to change { order.reload.status }

      expect(response).to have_http_status(:not_found)
    end

    it "allows a guest buyer with the order-specific access token to cancel" do
      order = create(:order, :pending, event: event, user: nil)
      token = GuestOrderAccess.issue!(order)

      post "/api/v1/orders/#{order.id}/cancel", headers: { "X-Guest-Order-Token" => token }

      expect(response).to have_http_status(:ok)
      expect(order.reload).to be_cancelled
    end

    it "does not allow one guest order token to access another order" do
      first_order = create(:order, :pending, event: event, user: nil)
      second_order = create(:order, :pending, event: event, user: nil)
      token = GuestOrderAccess.issue!(first_order)

      post "/api/v1/orders/#{second_order.id}/cancel", headers: { "X-Guest-Order-Token" => token }

      expect(response).to have_http_status(:not_found)
      expect(second_order.reload).to be_pending
    end

    it "allows the authenticated buyer to cancel a pending order" do
      user = create(:user)
      order = create(:order, :pending, event: event, user: user)
      ticket = create(:ticket, order: order, ticket_type: ga_ticket, event: event)
      ga_ticket.update!(quantity_sold: 1)

      post "/api/v1/orders/#{order.id}/cancel", headers: auth_headers(user)

      expect(response).to have_http_status(:ok)
      expect(order.reload).to be_cancelled
      expect(ticket.reload).to be_cancelled
      expect(ga_ticket.reload.quantity_sold).to eq(0)
    end

    it "does not allow a different user to cancel a pending order" do
      owner = create(:user)
      other_user = create(:user)
      order = create(:order, :pending, event: event, user: owner)

      post "/api/v1/orders/#{order.id}/cancel", headers: auth_headers(other_user)

      expect(response).to have_http_status(:not_found)
      expect(order.reload).to be_pending
    end
  end
end

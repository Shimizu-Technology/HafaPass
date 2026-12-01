# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Fundraiser commerce (catalog-only checkout and promoter links)", type: :request do
  let(:profile) { create(:organizer_profile) }
  let(:organization) { profile.organization }
  let(:owner) { profile.user }
  let(:event) do
    create(:event, :published, organizer_profile: profile, title: "Alumni Scholarship Fundraiser",
      fee_policy: :buyer_pays, buyer_fee_percent: 100, max_capacity: 1)
  end
  let(:ticket_type) { create(:ticket_type, event: event, name: "Gala Seat", price_cents: 5000, quantity_available: 1) }
  let(:donation) do
    create(:catalog_item, :donation, event: event, name: "Scholarship Fund Donation",
      description: "Donations are tax-deductible under 501(c)(3) EIN 66-0123456.",
      price_cents: 2500, minimum_price_cents: 25, maximum_price_cents: 100_000)
  end
  let(:merch) do
    create(:catalog_item, event: event, name: "Alumni Polo", description: "Pick up at check-in desk.",
      kind: :merchandise, price_cents: 3500, inventory_quantity: 2)
  end
  let(:promoter) { create(:promoter, event: event, name: "Class of 98", code: "CLASS98", commission_bps: 1000) }
  let(:terms_version) { PolicyRegistry.buyer_terms[:version] }

  def with_launch_env(scope:, capabilities: nil)
    original_scope = ENV["HAFAPASS_LAUNCH_SCOPE"]
    original_caps = ENV["HAFAPASS_LAUNCH_CAPABILITIES"]
    ENV["HAFAPASS_LAUNCH_SCOPE"] = scope
    capabilities.nil? ? ENV.delete("HAFAPASS_LAUNCH_CAPABILITIES") : ENV["HAFAPASS_LAUNCH_CAPABILITIES"] = capabilities
    yield
  ensure
    original_scope.nil? ? ENV.delete("HAFAPASS_LAUNCH_SCOPE") : ENV["HAFAPASS_LAUNCH_SCOPE"] = original_scope
    original_caps.nil? ? ENV.delete("HAFAPASS_LAUNCH_CAPABILITIES") : ENV["HAFAPASS_LAUNCH_CAPABILITIES"] = original_caps
  end

  def post_order(overrides = {})
    post "/api/v1/orders", params: {
      event_id: event.id,
      buyer_name: "Maria Santos",
      buyer_email: "maria@example.com",
      terms_accepted: true,
      terms_version: terms_version,
      line_items: []
    }.merge(overrides), as: :json
  end

  describe "donation-only and merch-only checkout" do
    it "completes a donation-only order with zero service fee, zero tickets, no manifest/wallet entries, and clear receipt + email wording" do
      # Fill the event's ticket capacity so we also prove donations skip ticket capacity.
      Commerce::OrderCreator.call(
        event: event,
        line_items: [{ ticket_type_id: ticket_type.id, quantity: 1 }],
        buyer_email: "attendee@example.com",
        buyer_name: "Attendee",
        payment_required: false
      )

      post_order(catalog_items: [{ catalog_item_id: donation.id, quantity: 1, amount_cents: 5000 }])
      expect(response).to have_http_status(:created), response.body

      payload = response.parsed_body
      order = Order.find(payload.fetch("id"))

      expect(order).to be_completed
      expect(order.subtotal_cents).to eq(5000)
      expect(order.service_fee_cents).to eq(0)
      expect(order.organizer_fee_cents).to eq(0)
      expect(order.total_cents).to eq(5000)
      expect(order.tickets).to be_empty
      expect(order.order_items.pluck(:item_kind)).to eq(["donation"])
      expect(order.order_items.first.metadata).to include("description" => donation.description)
      expect(order.order_items.first.catalog_fulfillment).to be_nil
      expect(order.catalog_item_holds.sole).to be_consumed
      expect(donation.reload.quantity_sold).to eq(1)

      # Presenter returns snapshotted donation description even if organizer edits the item later.
      donation.update!(description: "Edited later")
      presented = OrderPresenter.call(order.reload, include_tickets: true, guest_access_token: nil)
      expect(presented.fetch(:tickets)).to eq([])
      expect(presented.fetch(:order_items).first).to include(
        name: "Scholarship Fund Donation",
        item_kind: "donation",
        description: "Donations are tax-deductible under 501(c)(3) EIN 66-0123456.",
        subtotal_cents: 5000,
        fee_cents: 0
      )

      # Scanner manifest contains only the ticketed attendee, never the ticketless donation.
      manifest = Admissions::ManifestBuilder.call(event: event, actor: owner)
      expect(manifest.payload.fetch("tickets").map { |entry| entry["order_id"] }).not_to include(order.id)

      # Confirmation email shows donation item + tax-deductibility wording and never claims tickets were transferred.
      delivery = create(:message_delivery, order: order, event: event, template: "order_confirmation", recipient: order.buyer_email)
      email = EmailService.prepare_delivery_payload(delivery)
      expect(email.fetch("subject")).to eq("Your HåfaPass Order - Alumni Scholarship Fundraiser")
      expect(email.fetch("html")).to include("Your order is confirmed!", "Scholarship Fund Donation", "Donation",
        "Donations are tax-deductible under 501(c)(3) EIN 66-0123456.", "$50.00")
      expect(email.fetch("html")).not_to include("All tickets on this order were transferred", "Your Tickets")

      # Receipt PDF includes line item and snapshotted tax-deductibility wording.
      pdf_lines = ReceiptPdfGenerator.new(order).send(:receipt_lines)
      expect(pdf_lines).to include(
        a_string_including("Scholarship Fund Donation"),
        a_string_including("Donations are tax-deductible under 501(c)(3) EIN 66-0123456.")
      )
      expect(ReceiptPdfGenerator.new(order).generate).to start_with("%PDF")
    end

    it "enforces Stripe's $0.50 card minimum on catalog-only orders with a clear message" do
      SiteSetting.instance.update!(payment_mode: "test")
      allow(StripeService).to receive(:payment_enabled?).and_return(true)

      post_order(catalog_items: [{ catalog_item_id: donation.id, quantity: 1, amount_cents: 25 }])
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("error")).to eq(Commerce::OrderCreator::MINIMUM_CATALOG_CHARGE_MESSAGE)
      expect(Order.count).to eq(0)
    end

    it "refuses $0 catalog-only public orders (free add-ons or $0 donations) with no order or confirmation email created" do
      free_addon = create(:catalog_item, event: event, name: "Free Sticker", kind: :add_on, price_cents: 0, inventory_quantity: 5)
      zero_donation = create(:catalog_item, :donation, event: event, name: "Zero Min Donation", price_cents: 0, minimum_price_cents: 0)

      expect do
        post_order(catalog_items: [{ catalog_item_id: free_addon.id, quantity: 1 }])
      end.not_to change { [Order.count, MessageDelivery.count] }
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("error")).to eq(Commerce::OrderCreator::MINIMUM_CATALOG_CHARGE_MESSAGE)
      expect(free_addon.reload.available_quantity).to eq(5)

      expect do
        post_order(catalog_items: [{ catalog_item_id: zero_donation.id, quantity: 1, amount_cents: 0 }])
      end.not_to change { [Order.count, MessageDelivery.count] }
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("error")).to eq(Commerce::OrderCreator::MINIMUM_CATALOG_CHARGE_MESSAGE)
    end

    it "does not require event waivers for donation-only or merch-only orders while still requiring them for ticket orders" do
      create(:event_waiver, event: event, title: "Attendance Liability Waiver", version: "1.0", required: true)

      post_order(catalog_items: [{ catalog_item_id: donation.id, quantity: 1, amount_cents: 1000 }])
      expect(response).to have_http_status(:created), response.body
      expect(Order.find(response.parsed_body.fetch("id")).waiver_acceptances).to be_empty

      post_order(catalog_items: [{ catalog_item_id: merch.id, quantity: 1 }])
      expect(response).to have_http_status(:created), response.body
      expect(Order.find(response.parsed_body.fetch("id")).waiver_acceptances).to be_empty

      post_order(line_items: [{ ticket_type_id: ticket_type.id, quantity: 1 }])
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("error")).to include("Attendance Liability Waiver")
    end

    it "handles merch-only inventory locking, fulfillment creation, stock enforcement, and expiry release" do
      allow(StripeService).to receive(:create_payment_intent).and_return(double(id: "pi_merch_1", client_secret: "cs_1"))

      # Reserve 2 (all stock) via pending order, then verify a second buyer is blocked until expiry.
      pending_result = Commerce::OrderCreator.call(
        event: event,
        line_items: [],
        catalog_items: [{ catalog_item_id: merch.id, quantity: 2 }],
        buyer_email: "first@example.com",
        buyer_name: "First",
        payment_required: true
      )
      expect(pending_result.order).to be_pending
      expect(merch.reload.available_quantity).to eq(0)

      expect do
        Commerce::OrderCreator.call(
          event: event,
          line_items: [],
          catalog_items: [{ catalog_item_id: merch.id, quantity: 1 }],
          buyer_email: "second@example.com",
          buyer_name: "Second",
          payment_required: false
        )
      end.to raise_error(Commerce::OrderCreator::CheckoutError, /Only 0 remain for Alumni Polo/)

      pending_result.order.update!(expires_at: 1.minute.ago)
      expect(Commerce::OrderLifecycle.expire!(pending_result.order)).to be(true)
      expect(merch.reload.available_quantity).to eq(2)

      # Now merch-only purchase succeeds and creates a pending CatalogFulfillment.
      post_order(catalog_items: [{ catalog_item_id: merch.id, quantity: 1 }])
      expect(response).to have_http_status(:created), response.body
      order = Order.find(response.parsed_body.fetch("id"))
      expect(order).to be_completed
      expect(order.tickets).to be_empty
      expect(order.order_items.sole.catalog_fulfillment).to be_pending
      expect(merch.reload.quantity_sold).to eq(1)
      expect(merch.available_quantity).to eq(1)
    end

    it "skips waiting-room admission for unlimited donation-only orders while requiring it for limited-stock merch" do
      ticket_type
      admin = create(:user, :admin)
      patch "/api/v1/admin/events/#{event.id}/waiting_room",
        params: { enabled: true, admissions_per_second: 3 }, headers: auth_headers(admin), as: :json
      expect(response).to have_http_status(:ok)

      # Unlimited donation-only order succeeds with no waiting_room_token.
      post_order(catalog_items: [{ catalog_item_id: donation.id, quantity: 1, amount_cents: 1000 }])
      expect(response).to have_http_status(:created), response.body

      # Limited-stock merch-only order still requires waiting room admission.
      post_order(catalog_items: [{ catalog_item_id: merch.id, quantity: 1 }])
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body.fetch("code")).to eq("waiting_room_required")
    end

    it "applies event-wide order questions on catalog-only orders while skipping ticket-scoped questions" do
      order_q = create(:registration_question, event: event, scope: :order, prompt: "Graduating class", required: true)
      create(:registration_question, event: event, scope: :ticket, prompt: "Meal choice", required: true)

      post_order(catalog_items: [{ catalog_item_id: donation.id, quantity: 1, amount_cents: 1000 }])
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("error")).to include("Graduating class")

      post_order(
        catalog_items: [{ catalog_item_id: donation.id, quantity: 1, amount_cents: 1000 }],
        registration_answers: { order_q.id.to_s => "1998" }
      )
      expect(response).to have_http_status(:created), response.body
      order = Order.find(response.parsed_body.fetch("id"))
      expect(order.registration_responses.sole.answer).to eq("value" => "1998")
    end

    it "rejects a waitlist offer token when line_items is empty" do
      entry = create(:waitlist_entry, event: event, ticket_type: ticket_type, email: "maria@example.com", quantity: 1)
      offer = create(:waitlist_offer, waitlist_entry: entry, event: event, ticket_type: ticket_type, quantity: 1)

      post_order(
        catalog_items: [{ catalog_item_id: donation.id, quantity: 1, amount_cents: 1000 }],
        waitlist_offer_token: WaitlistCredential.offer(offer)
      )
      expect(response).to have_http_status(:unprocessable_content)
    end
  end

  describe "downstream flows on ticketless orders" do
    let!(:catalog_order) do
      post_order(
        catalog_items: [
          { catalog_item_id: donation.id, quantity: 1, amount_cents: 2500 },
          { catalog_item_id: merch.id, quantity: 1 }
        ],
        referral_code: promoter.code
      )
      expect(response).to have_http_status(:created), response.body
      Order.find(response.parsed_body.fetch("id"))
    end

    it "handles partial and full refunds, restores merch stock, reverses promoter commission, and exposes refund options" do
      options = Commerce::OrganizerRefundOptions.call(catalog_order)
      expect(options).to include(tickets: [], refundable_cents: 6000, unavailable_reason: nil)

      # Mixed merch ($35) + donation ($25) order earns promoter commission on merch only ($3.50)
      expect(catalog_order.promoter_commission_entries.earned.sum(:amount_cents)).to eq(350)

      # Partial refund ($20.00)
      partial = Commerce::RefundCreator.call(
        order: catalog_order,
        amount_cents: 2000,
        reason: "Partial adjustment",
        requested_by: owner,
        idempotency_key: "fundraiser-partial-1"
      )
      expect(partial).to be_succeeded
      expect(catalog_order.reload).to be_partially_refunded
      expect(merch.reload.quantity_sold).to eq(1)

      # Full remaining refund ($40.00) releases merch stock and cancels unfulfilled fulfillment.
      final = Commerce::RefundCreator.call(
        order: catalog_order.reload,
        amount_cents: 4000,
        reason: "Full refund",
        requested_by: owner,
        idempotency_key: "fundraiser-full-2"
      )
      expect(final).to be_succeeded
      expect(catalog_order.reload).to be_refunded
      expect(merch.reload.quantity_sold).to eq(0)
      expect(catalog_order.order_items.item_merchandise.sole.catalog_fulfillment.reload).to be_cancelled
      expect(catalog_order.promoter_commission_entries.sum(:amount_cents)).to eq(0)
    end

    it "reconciles payout statements and settlements with zero platform fee" do
      settlement = Settlements::Calculator.call(event)
      expect(settlement.attributes.fetch(:gross_cents)).to eq(6000)
      expect(settlement.attributes.fetch(:platform_fee_cents)).to eq(0)
      expect(settlement.attributes.fetch(:organizer_proceeds_cents)).to eq(6000)

      statement = PayoutStatement.call(event: event)
      expect(statement.fetch(:reconciles)).to be(true)
      expect(statement.dig(:totals, :gross_cents)).to eq(6000)
    end

    it "includes ticketless orders in organizer reports, orders view, sales CSV export, and series report" do
      # Organizer reports
      sales_report = EventReportingService.new(event: event, params: {}).sales
      expect(sales_report.dig(:summary, :gross_sales_cents)).to eq(6000)
      expect(sales_report.dig(:summary, :unique_orders)).to eq(1)
      expect(sales_report.dig(:summary, :tickets_issued)).to eq(0)

      # Organizer attendees?view=orders & CSV export
      get "/api/v1/organizer/events/#{event.id}/attendees", params: { view: "orders", payment_environment: "all" }, headers: auth_headers(owner)
      expect(response).to have_http_status(:ok)
      rows = response.parsed_body.fetch("attendees")
      expect(rows.map { |r| r["order_number"] }).to include(catalog_order.reference)
      row = rows.find { |r| r["order_number"] == catalog_order.reference }
      expect(row.fetch("ticket_count")).to eq(0)
      expect(row.fetch("ticket_type")).to include("Scholarship Fund Donation", "Alumni Polo")

      query = OrganizerSalesQuery.new(event: event, params: { view: "orders", payment_environment: "all" }, attendee_access: true)
      export_rows = OrganizerSalesExport.new(query: query, columns: %w[order_number name ticket_type total_paid],
        attendees: true, finance: true).each_row.to_a
      expect(export_rows.flatten.join(" ")).to include(catalog_order.reference, "Scholarship Fund Donation", "60.00")

      # Series report
      series = create(:event_series, organization: organization)
      series.event_series_memberships.create!(event: event, position: 0)
      series_report = EventSeriesReport.call(series)
      expect(series_report.dig(:groups, :combined, :gross_cents)).to eq(6000)
      expect(series_report.dig(:groups, :combined, :organizer_proceeds_cents)).to eq(6000)
    end

    it "handles cancellation refund runs, guest recovery, and never-fulfilled reconcile cleanly" do
      # Guest email recovery job finds ticketless guest orders without crashing
      expect { OrderRecoveryRequestJob.perform_now(email: "maria@example.com", request_id: "req-fundraiser-1") }
        .to change { MessageDelivery.where(template: "order_recovery").count }.by(1)

      # Guest account purchase recovery claims ticketless orders
      buyer_user = create(:user, email: "maria@example.com")
      allow(ClerkIdentity).to receive(:verified_email_addresses).and_return(["maria@example.com"])
      recovery = GuestPurchaseRecovery.call(user: buyer_user)
      expect(recovery[:recovered_orders_count]).to eq(1)
      expect(recovery[:recovered_tickets_count]).to eq(0)
      expect(catalog_order.reload.user_id).to eq(buyer_user.id)

      # Never-fulfilled reconcile does not misclassify a completed ticketless order
      reconcile = Commerce::NeverFulfilledReconcile.call(dry_run: true, payment_ids: catalog_order.payments.pluck(:id))
      expect(reconcile.assessments.map(&:disposition)).not_to include("classify")

      # Cancellation refund preview counts ticketless paid orders cleanly
      summary = EventCancellationRefunds.preview(event)
      expect(summary[:count]).to eq(1)
      expect(summary[:total_cents]).to eq(6000)
    end
  end

  describe "promoter ?ref= attribution end-to-end" do
    it "attributes ticket, merch, and donation orders to the promoter while earning commission only on tickets and merch (excluding donations)" do
      # 1. Ticket order ($50.00) with ?ref= earns 10% = $5.00
      post_order(
        line_items: [{ ticket_type_id: ticket_type.id, quantity: 1 }],
        referral_code: promoter.code.downcase
      )
      expect(response).to have_http_status(:created), response.body
      ticket_order = Order.find(response.parsed_body.fetch("id"))
      expect(ticket_order.referral_attribution.promoter).to eq(promoter)
      expect(ticket_order.promoter_commission_entries.earned.sum(:amount_cents)).to eq(500)

      # 2. Merch-only order ($35.00) with ?ref= earns 10% = $3.50
      post_order(
        catalog_items: [{ catalog_item_id: merch.id, quantity: 1 }],
        referral_code: promoter.code
      )
      expect(response).to have_http_status(:created), response.body
      merch_order = Order.find(response.parsed_body.fetch("id"))
      expect(merch_order.referral_attribution.promoter).to eq(promoter)
      expect(merch_order.promoter_commission_entries.earned.sum(:amount_cents)).to eq(350)

      # 3. Donation-only order ($40.00) with ?ref= is attributed but earns $0 commission
      post_order(
        catalog_items: [{ catalog_item_id: donation.id, quantity: 1, amount_cents: 4000 }],
        referral_code: promoter.code
      )
      expect(response).to have_http_status(:created), response.body
      donation_order = Order.find(response.parsed_body.fetch("id"))
      expect(donation_order.referral_attribution.promoter).to eq(promoter)
      expect(donation_order.promoter_commission_entries).to be_empty

      # 4. Promoter report reflects all 3 attributed orders and commission on ticket + merch only ($5.00 + $3.50 = $8.50)
      get "/api/v1/organizer/events/#{event.id}/promoters", headers: auth_headers(owner)
      expect(response).to have_http_status(:ok)
      row = response.parsed_body.fetch("promoters").find { |entry| entry["id"] == promoter.id }
      expect(row).to include(
        "code" => "CLASS98",
        "attributed_orders" => 3,
        "earned_cents" => 850,
        "reversed_cents" => 0,
        "net_commission_cents" => 850
      )
    end

    it "does not block checkout when ?ref= is unknown or paused" do
      promoter.update!(active: false)
      post_order(
        catalog_items: [{ catalog_item_id: donation.id, quantity: 1, amount_cents: 1500 }],
        referral_code: promoter.code
      )
      expect(response).to have_http_status(:created), response.body
      order = Order.find(response.parsed_body.fetch("id"))
      expect(order.referral_attribution).to be_nil

      post_order(
        catalog_items: [{ catalog_item_id: donation.id, quantity: 1, amount_cents: 1500 }],
        referral_code: "UNKNOWN_UTM_REF"
      )
      expect(response).to have_http_status(:created), response.body
    end
  end

  describe "capability gating smoke test (advanced_sales_tools OFF vs ON)" do
    it "hides catalog items on public event and refuses catalog checkout cleanly when advanced_sales_tools is off" do
      donation
      with_launch_env(scope: "general_admission") do
        get "/api/v1/events/#{event.slug}"
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body.fetch("catalog_items")).to eq([])

        post_order(catalog_items: [{ catalog_item_id: donation.id, quantity: 1, amount_cents: 1000 }])
        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body.fetch("error")).to eq("Advanced sales tools is not available for this release.")
      end

      with_launch_env(scope: "general_admission", capabilities: "advanced_sales_tools") do
        get "/api/v1/events/#{event.slug}"
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body.fetch("catalog_items").map { |i| i["id"] }).to eq([donation.id])

        post_order(catalog_items: [{ catalog_item_id: donation.id, quantity: 1, amount_cents: 1000 }])
        expect(response).to have_http_status(:created), response.body
      end
    end
  end
end

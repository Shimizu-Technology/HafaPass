# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Public checkout for a pass with a withheld age-restricted night", type: :request do
  let(:event) { create(:event, :published, starts_at: 3.days.from_now) }
  let(:visible_night) { create(:event, :published, organization: event.organization, starts_at: 3.days.from_now) }
  let(:withheld_night) do
    create(:event, :published, organization: event.organization, starts_at: 4.days.from_now,
      age_restriction: :twenty_one_plus, title: "Private late show", slug: "private-late-show",
      policy_hold_at: Time.current, policy_hold_scope: "hidden", policy_hold_reason: "Private hold reason")
  end
  let!(:pass_type) do
    create(:ticket_type, :free, event: event, is_pass: true).tap do |ticket_type|
      TicketTypeIncludedEvent.create!(ticket_type: ticket_type, included_event: visible_night, position: 0)
      TicketTypeIncludedEvent.create!(ticket_type: ticket_type, included_event: withheld_night, position: 1)
    end
  end

  def checkout_payload(types: [pass_type], key: nil, **attributes)
    {
      event_id: event.id,
      buyer_name: "Synthetic Buyer",
      buyer_email: "hidden-pass-spec@example.invalid",
      terms_accepted: true,
      terms_version: PolicyRegistry.buyer_terms[:version],
      line_items: types.map { |ticket_type| { ticket_type_id: ticket_type.id, quantity: 1 } }
    }.merge(key ? { checkout_key: key } : {}).merge(attributes)
  end

  def submit(**params)
    post "/api/v1/orders", params: checkout_payload(**params), as: :json
  end

  def public_event
    get "/api/v1/events/#{event.slug}"
    expect(response).to have_http_status(:ok)
    response.parsed_body
  end

  def publish_night
    withheld_night.update!(status: :published, policy_hold_at: nil, policy_hold_scope: nil, policy_hold_reason: nil)
  end

  def enable_waiting_room
    patch "/api/v1/admin/events/#{event.id}/waiting_room",
      params: { enabled: true, admissions_per_second: 3 }, headers: auth_headers(create(:user, :admin)), as: :json
    expect(response).to have_http_status(:ok)
  end

  it "refuses an outgoing checkout before creating an order or changing inventory" do
    expect(StripeService).not_to receive(:create_payment_intent)
    submit
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body).to eq(
      "code" => "ticket_selection_unavailable", "error" => "A selected ticket option is currently unavailable."
    )
    expect(event.orders).to be_empty
    expect(pass_type.reload.quantity_sold).to eq(0)
    expect(pass_type.inventory_holds).to be_empty
  end

  it "reports only a per-type availability reason in public JSON and leaves the other options available" do
    single = create(:ticket_type, :free, event: event)
    extra = create(:catalog_item, event: event)
    public_json = public_event
    expect(public_json).to include("purchasable" => true, "catalog_purchasable" => true)
    expect(public_json.fetch("catalog_items").pluck("id")).to include(extra.id)
    pass, normal = [pass_type, single].map { |type| public_json.fetch("ticket_types").find { |row| row.fetch("id") == type.id } }
    expect(pass).to include("on_sale" => false, "sale_unavailable_reason" => "ticket_selection_unavailable", "age_disclosure" => nil)
    expect(pass.fetch("included_events").pluck("id")).to eq([visible_night.id])
    expect(normal).to include("on_sale" => true)
    expect(normal).not_to have_key("sale_unavailable_reason")
    expect(response.body).not_to include(withheld_night.title, withheld_night.slug, withheld_night.policy_hold_reason)

    get "/api/v1/events"
    listed = response.parsed_body.fetch("events").find { |row| row.fetch("id") == event.id }
    expect(listed.fetch("ticket_types").find { |type| type.fetch("id") == pass_type.id }).to eq(pass)
    expect(response.body).not_to include(withheld_night.title, withheld_night.slug, withheld_night.policy_hold_reason)
  end

  it "refuses a paid mixed cart without substituting tickets or reserving catalog stock" do
    pass_type.update!(price_cents: 1_000)
    single = create(:ticket_type, :free, event: event)
    extra = create(:catalog_item, event: event)
    expect(StripeService).not_to receive(:payment_enabled?)
    expect(StripeService).not_to receive(:create_payment_intent)
    submit(types: [single, pass_type], key: "a" * 64, catalog_items: [{ catalog_item_id: extra.id, quantity: 1 }])
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body).to eq("code" => "ticket_selection_unavailable",
      "error" => "A selected ticket option is currently unavailable.", "checkout_recovery_required" => false)
    expect(event.orders).to be_empty
    expect(Payment.count).to eq(0)
    expect(InventoryHold.count).to eq(0)
    expect(CatalogItemHold.count).to eq(0)
    expect([single.reload.quantity_sold, pass_type.reload.quantity_sold, extra.reload.quantity_sold]).to eq([0, 0, 0])
    expect(CheckoutAttempt.sole).to be_status_rejected

    submit(types: [single], key: "b" * 64)
    expect(response).to have_http_status(:created)
    expect(single.reload.quantity_sold).to eq(1)
  end

  it "does not pause a pass for a hidden all-ages admission" do
    withheld_night.update!(age_restriction: :all_ages)
    row = public_event.fetch("ticket_types").sole
    expect(row).to include("on_sale" => true)
    expect(row).not_to have_key("sale_unavailable_reason")
    expect(row.fetch("included_events").pluck("id")).to eq([visible_night.id])
    submit
    expect(response).to have_http_status(:created)
    expect(pass_type.reload.quantity_sold).to eq(1)
  end

  it "does not pause for an archived restricted night that no longer grants admission" do
    withheld_night.update!(status: :archived, policy_hold_at: nil, policy_hold_scope: nil, policy_hold_reason: nil)
    expect(public_event.fetch("ticket_types").sole).to include("on_sale" => true, "age_disclosure" => nil)
    submit
    expect(response).to have_http_status(:created)
    expect(event.orders.sole.tickets.where.not(parent_ticket_id: nil).pluck(:event_id)).to eq([visible_night.id])
  end

  it "treats a proof night as withheld for ordinary buyers, including a buyer supplying the proof parameter" do
    withheld_night.update!(status: :draft)
    withheld_night.update!(title: "[LIVE MONEY TEST] Restricted Night", max_capacity: 1, live_money_proof_candidate: true)
    publish_night
    expect(public_event.fetch("ticket_types").sole).to include("on_sale" => false,
      "sale_unavailable_reason" => "ticket_selection_unavailable", "age_disclosure" => nil)
    submit(live_money_proof: true)
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body).to eq("code" => "ticket_selection_unavailable", "error" => "A selected ticket option is currently unavailable.")
  end

  it "uses a selling type override on an otherwise all-ages hidden admission" do
    withheld_night.update!(age_restriction: :all_ages)
    # The override column lands separately. Exercise the existing resolver's
    # ticket type interface without changing this branch's schema.
    type_with_override = Struct.new(:age_restriction_override).new(:eighteen_plus)
    allow(AgeRestrictions::Resolver).to receive(:effective_min_age).and_wrap_original do |method, event:, ticket_type: nil|
      method.call(event: event, ticket_type: ticket_type&.id == pass_type.id ? type_with_override : ticket_type)
    end
    expect(public_event.fetch("ticket_types").sole).to include("on_sale" => false,
      "sale_unavailable_reason" => "ticket_selection_unavailable")
    submit
    expect(response.parsed_body).to include("code" => "ticket_selection_unavailable")
  end

  it "restores a draft restricted night on publication, including through a warm public cache" do
    allow(Rails).to receive(:cache).and_return(ActiveSupport::Cache::MemoryStore.new)
    withheld_night.update!(status: :draft, policy_hold_at: nil, policy_hold_scope: nil, policy_hold_reason: nil)
    expect(public_event).to include("purchasable" => false, "sold_out" => false)
    expect(public_event.fetch("ticket_types").sole.fetch("included_events").pluck("id")).to eq([visible_night.id])
    submit
    expect(response.parsed_body).to include("code" => "ticket_selection_unavailable")

    publish_night
    row = public_event.fetch("ticket_types").sole
    expect(row).to include("on_sale" => true)
    expect(row).not_to have_key("sale_unavailable_reason")
    expect(row.dig("age_disclosure", "entries").pluck("admission_event_id")).to eq([withheld_night.id])
    submit
    expect(response).to have_http_status(:created)
  end

  it "restores the unmodified public rules after the organizer removes the restricted night" do
    allow(Rails).to receive(:cache).and_return(ActiveSupport::Cache::MemoryStore.new)
    expect(public_event.fetch("ticket_types").sole).to include("on_sale" => false)
    pass_type.ticket_type_included_events.find_by!(included_event: withheld_night).destroy!
    expect(public_event.fetch("ticket_types").sole).to include("on_sale" => true)
    submit
    expect(response).to have_http_status(:created)
    expect(event.orders.sole.tickets.where.not(parent_ticket_id: nil).pluck(:event_id)).to eq([visible_night.id])
  end

  it "preserves an exempt trusted organizer comp of the same pass" do
    result = Commerce::OrderCreator.call(event: event, line_items: checkout_payload.fetch(:line_items),
      buyer_email: "staff-comp@example.invalid", buyer_name: "Synthetic Recipient", source: "organizer_comp", complimentary: true)
    expect(result.order.age_acknowledgement_status).to eq("exempt")
    expect(result.order.age_acknowledgement_scope.pluck("admission_event_id")).to eq([withheld_night.id])
  end

  it "refuses the submitted waiting-room cart before entry or token consumption and admits an independent type" do
    single = create(:ticket_type, :free, event: event)
    enable_waiting_room
    path = "/api/v1/events/#{event.slug}/waiting_room"
    headers = { "X-Waiting-Room-Id" => "1" * 64 }
    selection = { ticket_type_ids: [single.id, pass_type.id] }
    post path, params: selection, headers: headers, as: :json
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body).to eq("code" => "ticket_selection_unavailable", "error" => "A selected ticket option is currently unavailable.")
    expect(CheckoutWaitingRoomEntry.count).to eq(0)

    post path, params: { ticket_type_ids: [single.id] }, headers: headers, as: :json
    token = response.parsed_body.fetch("admission_token")
    get path, params: selection, headers: headers
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body).to include("code" => "ticket_selection_unavailable")

    submit(types: [single, pass_type], key: "c" * 64, waiting_room_token: token)
    expect(response.parsed_body).to include("code" => "ticket_selection_unavailable", "checkout_recovery_required" => false)
    expect(CheckoutWaitingRoomEntry.sole).to have_attributes(order_id: nil, consumed_at: nil)
    expect(event.orders).to be_empty

    submit(types: [single], key: "d" * 64, waiting_room_token: token)
    expect(response).to have_http_status(:created)
    expect(CheckoutWaitingRoomEntry.sole.order_id).to eq(event.orders.sole.id)
  end

  it "checks public pass availability without taking commerce locks" do
    publish_night
    enable_waiting_room
    path = "/api/v1/events/#{event.slug}/waiting_room"
    headers = { "X-Waiting-Room-Id" => "4" * 64 }

    expect(Passes::Locking).not_to receive(:lock_events_for_line_items!)
    post path, params: { ticket_type_ids: [pass_type.id] }, headers: headers, as: :json
    expect(response).to have_http_status(:ok)
    get path, params: { ticket_type_ids: [pass_type.id] }, headers: headers
    expect(response).to have_http_status(:ok)
  end

  it "keeps code- and offer-only pass validation at reservation" do
    pass_type.update!(visibility: "hidden")
    code = create(:promo_code, event: event, kind: "access", ticket_types: [pass_type], discount_value: 0)
    entry = create(:waitlist_entry, :notified, event: event, ticket_type: pass_type, email: checkout_payload.fetch(:buyer_email))
    offer = create(:waitlist_offer, waitlist_entry: entry)
    enable_waiting_room
    path = "/api/v1/events/#{event.slug}/waiting_room"
    headers = { "X-Waiting-Room-Id" => "3" * 64 }
    selection = { ticket_type_ids: [pass_type.id] }

    get path, params: selection, headers: headers
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to include("status" => "rejoin")
    expect(response.body).not_to include(pass_type.name, withheld_night.title)

    post path, params: selection, headers: headers, as: :json
    token = response.parsed_body.fetch("admission_token")
    get path, params: selection, headers: headers.merge("X-Checkout-Code" => code.code,
      "X-Waitlist-Offer-Token" => WaitlistCredential.offer(offer))
    expect(response).to have_http_status(:ok)
    expect(response.body).not_to include(pass_type.name, withheld_night.title)

    [{ promo_code: code.code }, { waitlist_offer_token: WaitlistCredential.offer(offer) }].each do |credential|
      submit(waiting_room_token: token, **credential)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to include("code" => "ticket_selection_unavailable")
    end
    expect(CheckoutWaitingRoomEntry.sole).to have_attributes(order_id: nil, consumed_at: nil)
    expect(offer.reload).to be_offered
  end

  it "accepts an independent catalog-only donation while ticket sales for the pass are paused" do
    donation = create(:catalog_item, :donation, event: event)
    enable_waiting_room
    expect(public_event).to include("purchasable" => false, "catalog_purchasable" => true)
    submit(types: [], catalog_items: [{ catalog_item_id: donation.id, quantity: 1, amount_cents: 500 }])
    expect(response).to have_http_status(:created)
    order = event.orders.sole
    expect(order.tickets).to be_empty
    expect(order.order_items.sole.catalog_item_id).to eq(donation.id)
    expect(CheckoutWaitingRoomEntry.count).to eq(0)
  end

  it "keeps an existing waitlist offer and marks its claim unavailable until the night reopens" do
    entry = create(:waitlist_entry, :notified, event: event, ticket_type: pass_type)
    offer = create(:waitlist_offer, waitlist_entry: entry)
    token = WaitlistCredential.offer(offer)
    path = "/api/v1/waitlist_offers/#{token}"

    get path
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to include("sale_unavailable_reason" => Commerce::PublicPassAvailability::CODE)
    expect(response.body).not_to include(withheld_night.title)
    expect(offer.reload).to be_offered

    publish_night
    get path
    expect(response.parsed_body).not_to have_key("sale_unavailable_reason")
    expect(offer.reload).to be_offered
  end

  it "replays the exact existing paid reservation and consumed room token after visibility changes" do
    publish_night
    pass_type.update!(price_cents: 1_000)
    enable_waiting_room
    post "/api/v1/events/#{event.slug}/waiting_room", headers: { "X-Waiting-Room-Id" => "2" * 64 }
    token = response.parsed_body.fetch("admission_token")
    intent = double(id: "pi_hidden_pass_reservation", client_secret: "pi_hidden_pass_secret",
      allowed_payment_method_types: ["card"], payment_method_types: ["card"])
    allow(StripeService).to receive(:payment_enabled?).and_return(true)
    expect(StripeService).to receive(:create_payment_intent).once.and_return(intent)
    allow(StripeService).to receive(:publishable_key).and_return("pk_test_hidden_pass")
    payload = checkout_payload(key: "e" * 64, waiting_room_token: token)
    post "/api/v1/orders", params: payload, as: :json
    expect(response).to have_http_status(:created), response.body
    order = event.orders.sole
    expect(order).to be_pending
    expect(order.age_acknowledgement_scope.pluck("admission_event_id")).to eq([withheld_night.id])
    allow(intent).to receive_messages(status: "requires_payment_method", amount: order.total_cents, currency: "usd", livemode: false)
    expect(StripeService).to receive(:retrieve_payment_intent).once.and_return(intent)

    withheld_night.update!(policy_hold_at: Time.current, policy_hold_scope: "hidden", policy_hold_reason: "Private hold reason")
    expect(public_event.fetch("ticket_types").sole).to include("on_sale" => false)
    post "/api/v1/orders", params: payload, as: :json
    expect(response).to have_http_status(:created), response.body
    expect(response.parsed_body).to include("id" => order.id, "client_secret" => intent.client_secret)
    expect(CheckoutAttempt.sole.order_id).to eq(order.id)
    expect(event.orders.count).to eq(1)
    expect(order.inventory_holds.count).to eq(1)
    expect(order.payments.count).to eq(1)
  end
end

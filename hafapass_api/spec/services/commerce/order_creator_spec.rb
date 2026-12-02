require "rails_helper"
require "ostruct"

RSpec.describe Commerce::OrderCreator do
  let(:event) { create(:event, :published, organizer_profile: create(:organizer_profile, :verified)) }
  let(:ticket_type) { create(:ticket_type, event: event, price_cents: 1000) }

  it "blocks every commerce channel in production while the organizer is not verified" do
    allow(Rails.env).to receive(:production?).and_return(true)
    event.organizer_profile.update!(verification_status: :suspended)

    expect do
      described_class.call(
        event: event,
        line_items: [{ ticket_type_id: ticket_type.id, quantity: 1 }],
        buyer_email: "walkin@example.com",
        buyer_name: "Walk-in",
        payment_required: false,
        source: "box_office",
        payment_method: "door_cash"
      )
    end.to raise_error(described_class::CheckoutError, /not currently on sale/)
    expect(event.orders).to be_empty
  end

  it "sells at the box office in production without any per-event launch-gate reviews" do
    allow(Rails.env).to receive(:production?).and_return(true)
    allow(EmailService).to receive(:send_order_confirmation_async)

    result = described_class.call(
      event: event,
      line_items: [{ ticket_type_id: ticket_type.id, quantity: 1 }],
      buyer_email: "walkin@example.com", buyer_name: "Walk-in",
      payment_required: false, source: "box_office", payment_method: "door_cash"
    )

    expect(result.order).to be_persisted
  end

  it "rejects checkout for events that ended or are no longer published" do
    allow(StripeService).to receive(:payment_enabled?).and_return(false)
    checkout = lambda do
      described_class.call(
        event: event,
        line_items: [{ ticket_type_id: ticket_type.id, quantity: 1 }],
        buyer_email: "buyer@example.com",
        buyer_name: "Buyer"
      )
    end

    event.update!(starts_at: 2.days.ago, ends_at: 1.day.ago, doors_open_at: 2.days.ago - 30.minutes)
    expect(&checkout).to raise_error(described_class::CheckoutError, /not currently on sale/)

    event.update!(starts_at: 2.days.from_now, ends_at: 2.days.from_now + 2.hours,
      doors_open_at: 2.days.from_now - 30.minutes, status: :postponed)
    expect(&checkout).to raise_error(described_class::CheckoutError, /not currently on sale/)
    expect(event.orders).to be_empty
  end

  it "does not create a Stripe intent for an immediately settled box-office payment" do
    allow(StripeService).to receive(:payment_enabled?).and_return(true)
    allow(StripeService).to receive(:create_payment_intent)

    result = described_class.call(
      event: event,
      line_items: [{ ticket_type_id: ticket_type.id, quantity: 1 }],
      buyer_email: "walkin@example.com",
      buyer_name: "Walk-in",
      payment_required: false,
      service_fee: false,
      source: "box_office",
      payment_method: "door_cash"
    )

    expect(StripeService).not_to have_received(:create_payment_intent)
    expect(result.order).to be_completed
    expect(result.payment).to have_attributes(provider: "door_cash", status: "succeeded")
    expect(result.payment_intent).to be_nil
  end

  it "counts pending card-present holds against the dedicated door allocation" do
    ticket_type.update!(door_allocation: 1)
    first = described_class.call(
      event: event,
      line_items: [{ ticket_type_id: ticket_type.id, quantity: 1 }],
      buyer_email: "walkin@example.com",
      buyer_name: "Walk-in",
      payment_required: true,
      payment_provider: "boh_clover",
      service_fee: false,
      source: "box_office",
      payment_method: "door_card"
    )

    expect(first.order).to be_pending
    expect(ticket_type.reload.door_available_quantity).to eq(0)
    expect do
      described_class.call(
        event: event,
        line_items: [{ ticket_type_id: ticket_type.id, quantity: 1 }],
        buyer_email: "second@example.com",
        buyer_name: "Second walk-in",
        payment_required: false,
        service_fee: false,
        source: "box_office",
        payment_method: "door_cash"
      )
    end.to raise_error(described_class::CheckoutError, /Only 0 door tickets remain/)
  end

  [nil, 1].each do |allocation|
    %w[door_cash door_card].each do |method|
      it "F08 sells the cashier's last held seat with #{method} and door allocation #{allocation.inspect}" do
        allow(EmailService).to receive(:send_order_confirmation_async)
        event.update!(venue: create(:venue), max_capacity: 1)
        ticket_type.update!(quantity_available: 1, door_allocation: allocation)
        configuration = create(:event_seating_configuration, event: event)
        seat = create(:event_seat, event_seating_configuration: configuration, ticket_type: ticket_type)
        hold = Seating::HoldAllocator.call(event: event, event_seat_ids: [seat.id],
          accessibility_attested: false, source: "box_office")
        expect(ticket_type.reload.door_available_quantity).to eq(0)
        expect do
          Seating::HoldAllocator.call(event: event, event_seat_ids: [seat.id],
            accessibility_attested: false, source: "box_office")
        end.to raise_error(Seating::HoldAllocator::HoldError, /no longer available/)
        checkout = described_class.call(event: event,
          line_items: [{ ticket_type_id: ticket_type.id, quantity: 1 }],
          buyer_email: "cashier@example.invalid", buyer_name: "Walk-in",
          seat_hold_token: hold.token, source: "box_office", payment_method: method,
          payment_required: method == "door_card", payment_provider: method == "door_card" ? "boh_clover" : nil,
          service_fee: false)
        if method == "door_card"
          expect(checkout.order).to be_pending
          Commerce::OrderLifecycle.complete!(checkout.order, payment: checkout.payment,
            provider_amount_cents: checkout.order.total_cents, provider_currency: "usd")
        end
        expect(checkout.order.reload).to be_completed
        expect(checkout.order.tickets.sole.event_seat_id).to eq(seat.id)
        expect(hold.session.reload).to be_status_consumed
        expect(ticket_type.reload.quantity_sold).to eq(1)
        expect(ticket_type.door_available_quantity).to eq(0)
        expect do
          described_class.call(event: event, line_items: [{ ticket_type_id: ticket_type.id, quantity: 1 }],
            buyer_email: "competitor@example.invalid", buyer_name: "Another buyer", source: "box_office",
            payment_method: "door_cash", payment_required: false, service_fee: false)
        end.to raise_error(described_class::CheckoutError, /Only 0/)
      end
    end
  end

  it "cancels the provider intent and releases inventory when attaching it fails" do
    intent = OpenStruct.new(id: "pi_orphan_candidate", client_secret: "secret")
    allow(StripeService).to receive(:payment_enabled?).and_return(true)
    allow(StripeService).to receive(:create_payment_intent).and_return(intent)
    allow(StripeService).to receive(:cancel_payment_intent).and_return(
      OpenStruct.new(id: intent.id, status: "canceled")
    )
    allow_any_instance_of(Order).to receive(:update!).and_wrap_original do |original, attributes|
      raise ActiveRecord::StatementInvalid, "attach failed" if attributes.key?(:stripe_payment_intent_id)

      original.call(attributes)
    end

    expect do
      described_class.call(
        event: event,
        line_items: [{ ticket_type_id: ticket_type.id, quantity: 1 }],
        buyer_email: "buyer@example.com",
        buyer_name: "Buyer"
      )
    end.to raise_error(described_class::CheckoutError, "Payment setup failed")

    order = event.orders.last
    expect(StripeService).to have_received(:cancel_payment_intent).with(
      intent.id,
      idempotency_key: "cancel:payment-setup:#{order.payments.first.id}", payment: order.payments.first
    )
    expect(order.reload).to be_cancelled
    expect(order.inventory_holds).to all(be_released)
  end

  it "cancels an attached intent without exposing its secret if setup outlasts the reservation" do
    SiteSetting.instance.update!(payment_mode: "test")
    intent = OpenStruct.new(id: "pi_expired_setup", client_secret: "expired_secret",
      allowed_payment_method_types: ["card"], payment_method_types: ["card"])
    allow(StripeService).to receive(:create_payment_intent) do |sale_order, **|
      sale_order.update!(expires_at: 1.minute.ago)
      intent
    end
    allow(StripeService).to receive(:cancel_payment_intent).and_return(OpenStruct.new(status: "canceled"))
    # Expiry asks Stripe first: the intent is still unpaid.
    allow(StripeService).to receive(:retrieve_payment_intent) do |payment|
      OpenStruct.new(id: payment.provider_payment_id, status: "requires_payment_method", livemode: false)
    end
    result = described_class.call(event: event, line_items: [{ ticket_type_id: ticket_type.id, quantity: 1 }],
      buyer_email: "expired@example.invalid", buyer_name: "Expired Buyer", payment_required: true)
    expect(result.payment_intent).to be_nil
    expect(result.order).to be_expired
    expect(result.payment).to have_attributes(status: "cancelled", provider_payment_id: intent.id)
    expect(result.order.inventory_holds).to all(be_expired)
    expect(StripeService).to have_received(:cancel_payment_intent).with(intent.id,
      idempotency_key: "cancel:payment:#{result.payment.id}", payment: result.payment)
  end

  it "rejects a checkout that exceeds the active pricing tier allocation before payment setup" do
    create(
      :pricing_tier,
      ticket_type: ticket_type,
      tier_type: :quantity_based,
      quantity_limit: 2,
      quantity_sold: 1,
      price_cents: 500
    )
    allow(StripeService).to receive(:payment_enabled?).and_return(true)
    allow(StripeService).to receive(:create_payment_intent)

    expect do
      described_class.call(
        event: event,
        line_items: [{ ticket_type_id: ticket_type.id, quantity: 2 }],
        buyer_email: "buyer@example.com",
        buyer_name: "Buyer"
      )
    end.to raise_error(described_class::CheckoutError, /Only 1 ticket remains at the/)

    expect(StripeService).not_to have_received(:create_payment_intent)
    expect(event.orders).to be_empty
  end

  it "keeps the purchased name and price when current ticket inventory is edited" do
    allow(StripeService).to receive(:payment_enabled?).and_return(false)
    purchased_name = ticket_type.name

    result = described_class.call(
      event: event,
      line_items: [{ ticket_type_id: ticket_type.id, quantity: 1 }],
      buyer_email: "buyer@example.com",
      buyer_name: "Buyer"
    )
    item = result.order.order_items.first

    ticket_type.update!(name: "Renamed admission", price_cents: 9000)

    expect(item.reload).to have_attributes(name: purchased_name, unit_price_cents: 1000)
  end

  it "keeps a free ticket fully free with no flat service fee" do
    ticket_type.update!(price_cents: 0)
    allow(StripeService).to receive(:payment_enabled?).and_return(true)

    result = described_class.call(
      event: event,
      line_items: [{ ticket_type_id: ticket_type.id, quantity: 2 }],
      buyer_email: "free@example.com",
      buyer_name: "Free Buyer"
    )

    expect(result.order).to have_attributes(subtotal_cents: 0, service_fee_cents: 0, total_cents: 0, status: "completed")
    expect(result.payment).to be_nil
    expect(result.payment_intent).to be_nil
  end

  it "completes a free live-mode order while Stripe live readiness is unavailable" do
    SiteSetting.instance.update!(payment_mode: "live")
    allow(PlatformCapabilities).to receive(:enabled?).and_call_original
    allow(PlatformCapabilities).to receive(:enabled?).with("stripe_live").and_return(false)
    ticket_type.update!(price_cents: 0)
    expect(StripeService).not_to receive(:create_payment_intent)

    result = described_class.call(event: event,
      line_items: [{ ticket_type_id: ticket_type.id, quantity: 1 }],
      buyer_email: "free@example.com", buyer_name: "Free Buyer")

    expect(result.order).to have_attributes(total_cents: 0, status: "completed")
    expect(result.order.tickets.count).to eq(1)
    expect(result.payment).to be_nil
    expect(result.payment_intent).to be_nil
  end

  it "enforces a buyer limit across prior purchases using normalized email" do
    ticket_type.update!(max_per_buyer: 2, quantity_sold: 1)
    previous_order = create(:order, event: event, buyer_email: "BUYER@EXAMPLE.COM")
    create(:ticket, order: previous_order, event: event, ticket_type: ticket_type)
    allow(StripeService).to receive(:payment_enabled?).and_return(false)

    expect do
      described_class.call(
        event: event,
        line_items: [{ ticket_type_id: ticket_type.id, quantity: 2 }],
        buyer_email: " buyer@example.com ",
        buyer_name: "Buyer"
      )
    end.to raise_error(described_class::CheckoutError, /Purchase limit is 2/)
  end
  describe "initial release scope" do
    def scoped_checkout(**overrides)
      described_class.call(**{
        event: event, line_items: [{ ticket_type_id: ticket_type.id, quantity: 1 }],
        buyer_email: "test@example.com", buyer_name: "Tester", payment_required: false,
        require_registration_answers: true
      }.merge(overrides))
    end

    before { allow(LaunchCapabilities).to receive(:enabled?).and_return(false) }

    it "rejects an explicit seat hold before creating records" do
      expect { scoped_checkout(seat_hold_token: "disabled-seat-hold") }.to raise_error(described_class::CheckoutError, /Assigned seating/)
      expect(event.orders).to be_empty
    end

    it "rejects reserved ticket inventory even when no seat hold is supplied" do
      event.update!(venue: create(:venue))
      configuration = create(:event_seating_configuration, event: event)
      create(:event_seat, event_seating_configuration: configuration, ticket_type: ticket_type)
      expect { scoped_checkout }.to raise_error(described_class::CheckoutError, /Assigned seating/)
      expect(event.orders).to be_empty
    end

    it "rejects catalog items (extras/donations) before creating records" do
      catalog_item = create(:catalog_item, event: event, kind: :donation)
      expect { scoped_checkout(catalog_items: [{ catalog_item_id: catalog_item.id, quantity: 1 }]) }
        .to raise_error(described_class::CheckoutError, /Event extras and donations/)
      expect(event.orders).to be_empty
    end

    it "allows registration questions and waivers while still enforcing required answers and acceptances" do
      question = create(:registration_question, event: event, required: true)
      waiver = create(:event_waiver, event: event, required: true, version: "1.0")

      expect { scoped_checkout }.to raise_error(described_class::CheckoutError, /Invalid answer/)
      expect { scoped_checkout(registration_answers: { question.id.to_s => "FD Friars" }) }
        .to raise_error(described_class::CheckoutError, /You must accept the current version/)

      result = scoped_checkout(
        registration_answers: { question.id.to_s => "FD Friars" },
        waiver_acceptances: [{
          event_waiver_id: waiver.id,
          version: "1.0",
          ticket_type_id: ticket_type.id,
          index: 0,
          mode: "sign_now",
          participant_name: "Buyer",
          signed_name: "Buyer"
        }]
      )
      expect(result.order).to be_persisted
      expect(result.order.registration_responses.sole.answer).to eq("value" => "FD Friars")
      expect(result.order.waiver_acceptances.sole.event_waiver_id).to eq(waiver.id)
    end
  end

  describe "production paid checkout" do
    before do
      allow(Rails.env).to receive(:production?).and_return(true)
    end

    it "rejects simulated paid checkout without creating an order or contacting Stripe" do
      allow(StripeService).to receive(:create_payment_intent)
      expect do
        described_class.call(event: event, line_items: [{ ticket_type_id: ticket_type.id, quantity: 1 }],
          buyer_email: "test@example.com", buyer_name: "Tester", payment_required: true)
      end.to raise_error(described_class::CheckoutError, /has not turned on payments/)
      expect(event.orders).to be_empty
      expect(StripeService).not_to have_received(:create_payment_intent)
    end

    it "rejects an unrecorded positive-total checkout bypass" do
      expect do
        described_class.call(event: event, line_items: [{ ticket_type_id: ticket_type.id, quantity: 1 }],
          buyer_email: "test@example.com", buyer_name: "Tester", payment_required: false)
      end.to raise_error(described_class::CheckoutError, /recorded payment/)
      expect(event.orders).to be_empty
    end
  end
  it "retains a contradictory created intent and reservation for review without exposing or recreating the operation" do
    SiteSetting.instance.update!(payment_mode: "test")
    intent = OpenStruct.new(id: "pi_policy_mismatch", client_secret: "private_secret",
      allowed_payment_method_types: ["card"], payment_method_types: ["card", "us_bank_account"])
    allow(StripeService).to receive(:create_payment_intent).and_return(intent)
    allow(StripeService).to receive(:cancel_payment_intent)
    options = { event: event, line_items: [{ ticket_type_id: ticket_type.id, quantity: 1 }],
      buyer_email: "buyer@example.invalid", buyer_name: "Buyer", checkout_key_digest: "c" * 64,
      checkout_request_digest: "d" * 64 }
    expect { described_class.call(**options) }.to raise_error(described_class::CheckoutError, /support review/)
    order = event.orders.last
    expect(order).to be_pending
    expect(order.payments.last.provider_payment_id).to eq("pi_policy_mismatch")
    expect(order.inventory_holds).to all(be_active)
    expect(order.reconciliation_exceptions.open).to exist(code: "payment_method_policy_mismatch")
    expect(StripeService).not_to have_received(:cancel_payment_intent)
    allow(StripeService).to receive(:retrieve_payment_intent).and_return(
      OpenStruct.new(id: intent.id, client_secret: intent.client_secret, amount: order.total_cents,
        currency: "usd", livemode: false, status: "requires_payment_method",
        allowed_payment_method_types: ["card"], payment_method_types: ["card", "us_bank_account"]))
    expect { described_class.call(**options) }.to raise_error(Commerce::PaymentRecovery::RecoveryError, /support review/)
    expect(event.orders.count).to eq(1)
    expect(StripeService).to have_received(:create_payment_intent).once
  end
end

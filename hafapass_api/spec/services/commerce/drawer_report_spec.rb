# frozen_string_literal: true

require "rails_helper"

RSpec.describe Commerce::DrawerReport do
  include ActiveSupport::Testing::TimeHelpers

  let(:profile) { create(:organizer_profile, :verified) }
  let(:organization) { profile.organization }
  let(:event) do
    create(:event, :published, organization: organization, organizer_profile: profile,
      starts_at: guam(2027, 1, 30, 9), ends_at: guam(2027, 1, 30, 18),
      box_office_locations: ["Door", "Deal Depot"])
  end
  let(:adult) { create(:ticket_type, event: event, name: "Adult", price_cents: 1700, quantity_available: 100) }
  let(:child) { create(:ticket_type, event: event, name: "Child", price_cents: 1200, quantity_available: 100) }
  let(:seller_a) { create(:user, first_name: "Ana", last_name: "Cruz") }
  let(:seller_b) { create(:user, first_name: "Ben", last_name: "Santos") }

  before do
    allow(EmailService).to receive(:send_order_confirmation_async)
    [seller_a, seller_b].each do |staff|
      create(:organization_membership, organization: organization, user: staff, role: :box_office)
      create(:event_staff_assignment, event: event, user: staff, role: :box_office)
    end
  end

  def create_cash_sale!(seller:, location:, ticket_type:, quantity:, at:)
    travel_to(at) do
      Commerce::CashSaleCreator.call(
        event: event,
        user: seller,
        parameters: {
          line_items: [{ ticket_type_id: ticket_type.id, quantity: quantity }],
          payment_method: "door_cash",
          sales_location: location
        },
        idempotency_key: "cash-#{SecureRandom.hex(6)}"
      ).order
    end
  end

  def create_door_card_sale!(seller:, location:, ticket_type:, quantity:, buyer_fee_cents:, at:)
    travel_to(at) do
      subtotal = ticket_type.price_cents * quantity
      fees = buyer_fee_cents * quantity
      total = subtotal + fees
      order = create(:order, :completed, event: event, sold_by: seller, source: "box_office",
        payment_method: "door_card_link", sales_location: location,
        subtotal_cents: subtotal, service_fee_cents: fees, total_cents: total, completed_at: at)
      item = create(:order_item, order: order, ticket_type: ticket_type, name: ticket_type.name,
        unit_price_cents: ticket_type.price_cents, quantity: quantity, subtotal_cents: subtotal,
        fee_cents: fees, organizer_proceeds_cents: subtotal)
      create(:fee_component, order: order, kind: "platform", amount_cents: fees, estimated: true)
      create(:payment, :succeeded, order: order, provider: "stripe", amount_cents: total)
      quantity.times { create(:ticket, event: event, order: order, order_item: item, ticket_type: ticket_type) }
      order
    end
  end

  def refund_cash_order!(order, quantity: 1)
    item = order.order_items.sole
    refund_amount = item.unit_price_cents * quantity
    refund = create(:refund, order: order, payment: order.payments.sole, amount_cents: refund_amount)
    create(:refund_item, refund: refund, order_item: item, amount_cents: refund_amount,
      organizer_proceeds_cents: refund_amount, fee_cents: 0, quantity: quantity)
    order.tickets.order(:id).limit(quantity).update_all(status: Ticket.statuses[:cancelled])
    fully = order.refunds.succeeded.sum(:amount_cents) >= order.total_cents
    order.update_columns(status: Order.statuses[fully ? :refunded : :partially_refunded], refund_amount_cents: refund_amount)
    refund
  end

  it "reconciles exactly with settlement calculator and payout statement across two sellers, two locations, and a refunded cash sale" do
    t1 = guam(2027, 1, 29, 14, 0)
    t2 = guam(2027, 1, 30, 9, 30)
    t3 = guam(2027, 1, 30, 10, 15)
    t4 = guam(2027, 1, 30, 11, 0)

    # Seller A at Deal Depot: 2 adults cash ($34.00) + 1 adult refunded ($17.00) -> net $17.00, 1 active ticket
    deal_depot_cash = create_cash_sale!(seller: seller_a, location: "Deal Depot", ticket_type: adult, quantity: 2, at: t1)
    refund_cash_order!(deal_depot_cash, quantity: 1)

    # Seller A at Door: 3 children cash ($36.00)
    create_cash_sale!(seller: seller_a, location: "Door", ticket_type: child, quantity: 3, at: t2)

    # Seller B at Door: 2 adults cash ($34.00) + 1 adult phone card ($17.00 + $1.50 fee = $18.50)
    create_cash_sale!(seller: seller_b, location: "Door", ticket_type: adult, quantity: 2, at: t3)
    create_door_card_sale!(seller: seller_b, location: "Door", ticket_type: adult, quantity: 1, buyer_fee_cents: 150, at: t4)

    # Seller B at Deal Depot: 1 child fully refunded cash ($12.00 gross - $12.00 refunded = $0.00 net)
    fully_refunded_cash = create_cash_sale!(seller: seller_b, location: "Deal Depot", ticket_type: child, quantity: 1, at: t4)
    refund_cash_order!(fully_refunded_cash, quantity: 1)

    # Non-box-office online order on same event (must stay out of drawer report, included in settlement)
    record_card_sale!(event, ticket_type: adult, quantity: 4, buyer_fee_cents: 150, processing_fee_cents: 220, completed_at: t2)

    report = described_class.call(event: event)
    settlement = Settlements::Calculator.call(event)
    statement = PayoutStatement.call(event: event, at: guam(2027, 1, 30, 19, 0))

    # Expected totals:
    # Seller A: Deal Depot cash net $17 (gross $34, refunded $17, 1 ticket) + Door cash $36 (3 tickets)
    #           => orders: 2, tickets: 4, cash_gross: 7000, cash_refunded: 1700, cash: 5300, card: 0, total: 5300
    # Seller B: Door cash $34 (2 tickets) + Door card $18.50 (1 ticket, proceeds $17) + Deal Depot refunded cash $0 (gross $12, ref $12, 0 tickets)
    #           => orders: 3, tickets: 3, cash_gross: 4600, cash_refunded: 1200, cash: 3400, card: 1850, total: 5250, proceeds: 5100
    # Grand total: orders: 5, tickets: 7, cash_gross: 11600, cash_refunded: 2900, cash: 8700, card: 1850, total: 10550, proceeds: 10400

    expect(report[:totals]).to include(
      orders_count: 5,
      tickets_count: 7,
      cash_gross_cents: 11_600,
      cash_refunded_cents: 2900,
      cash_cents: 8700,
      cash_proceeds_cents: 8700,
      card_gross_cents: 1850,
      card_refunded_cents: 0,
      card_cents: 1850,
      card_proceeds_cents: 1700,
      total_cents: 10_550,
      organizer_proceeds_cents: 10_400
    )

    # Seller rows sum identically to totals
    expect(report[:by_seller].map { |r| r[:seller_name] }).to eq(["Ana Cruz", "Ben Santos"])
    expect(report[:by_seller].sum { |r| r[:orders_count] }).to eq(report[:totals][:orders_count])
    expect(report[:by_seller].sum { |r| r[:tickets_count] }).to eq(report[:totals][:tickets_count])
    expect(report[:by_seller].sum { |r| r[:cash_cents] }).to eq(report[:totals][:cash_cents])
    expect(report[:by_seller].sum { |r| r[:card_cents] }).to eq(report[:totals][:card_cents])
    expect(report[:by_seller].sum { |r| r[:total_cents] }).to eq(report[:totals][:total_cents])

    # Location rows sum identically to totals
    expect(report[:by_location].map { |r| r[:location] }).to eq(["Deal Depot", "Door"])
    deal_depot = report[:by_location].find { |r| r[:location] == "Deal Depot" }
    door = report[:by_location].find { |r| r[:location] == "Door" }
    expect(deal_depot).to include(orders_count: 2, tickets_count: 1, cash_gross_cents: 4600, cash_refunded_cents: 2900, cash_cents: 1700, card_cents: 0)
    expect(door).to include(orders_count: 3, tickets_count: 6, cash_gross_cents: 7000, cash_refunded_cents: 0, cash_cents: 7000, card_cents: 1850)
    expect(report[:by_location].sum { |r| r[:cash_cents] }).to eq(report[:totals][:cash_cents])
    expect(report[:by_location].sum { |r| r[:card_cents] }).to eq(report[:totals][:card_cents])

    # Exact reconciliation with Settlement Calculator and Payout Statement!
    expect(statement[:reconciles]).to be(true)
    expect(statement[:contradictions]).to eq([])
    expect(statement[:totals][:door_cash_cents]).to eq(report[:totals][:cash_cents])
    expect(statement[:box_office_breakdown][:totals]).to eq(report[:totals])
    expect(statement[:box_office_breakdown][:by_seller]).to eq(report[:by_seller])
    expect(statement[:box_office_breakdown][:by_location]).to eq(report[:by_location])

    # Online card (4 * 1700 = 6800 proceeds) + box office proceeds (10400) == settlement organizer_proceeds_cents (17200)
    expect(settlement.attributes[:organizer_proceeds_cents]).to eq(6800 + report[:totals][:organizer_proceeds_cents])
    expect_statement_to_reconcile(statement, event)

    # Payout statement CSV includes seller and location breakdown rows
    csv_rows = PayoutStatement.new(event: event, at: guam(2027, 1, 30, 19, 0)).csv_rows
    expect(csv_rows.select { |r| r[0] == "Box office by seller" }.map { |r| r[1] }).to eq(["Ana Cruz", "Ben Santos"])
    expect(csv_rows.select { |r| r[0] == "Box office by location" }.map { |r| r[1] }).to eq(["Deal Depot", "Door"])
  end

  it "interprets offsetless wall times in the event's named zone (Pacific/Guam) and uses half-open [start, end) intervals" do
    morning = guam(2027, 1, 30, 9, 30)
    exact_boundary = guam(2027, 1, 30, 12, 0)
    afternoon = guam(2027, 1, 30, 14, 30)

    create_cash_sale!(seller: seller_a, location: "Door", ticket_type: adult, quantity: 2, at: morning)
    create_cash_sale!(seller: seller_b, location: "Door", ticket_type: adult, quantity: 1, at: exact_boundary)
    create_cash_sale!(seller: seller_b, location: "Door", ticket_type: child, quantity: 1, at: afternoon)

    # Even when Rails Time.zone is UTC, offsetless wall times are interpreted in Pacific/Guam.
    Time.use_zone("UTC") do
      morning_shift = described_class.call(event: event, from: "2027-01-30T08:00", to: "2027-01-30T12:00")
      expect(morning_shift[:totals]).to include(orders_count: 1, tickets_count: 2, cash_cents: 3400)
      expect(morning_shift[:by_seller].map { |r| r[:seller_name] }).to eq(["Ana Cruz"])

      afternoon_shift = described_class.call(event: event, from: "2027-01-30T12:00", to: "2027-01-30T18:00")
      expect(afternoon_shift[:totals]).to include(orders_count: 2, tickets_count: 2, cash_cents: 2900)
      expect(afternoon_shift[:by_seller].map { |r| r[:seller_name] }).to eq(["Ben Santos"])

      # Adjacent shifts partition the day without double-counting the 12:00:00 boundary sale.
      expect(morning_shift[:totals][:orders_count] + afternoon_shift[:totals][:orders_count]).to eq(3)
      expect(morning_shift[:totals][:cash_cents] + afternoon_shift[:totals][:cash_cents]).to eq(6300)
    end
  end

  it "rejects invalid, inverted, or zero-width shift timestamps" do
    expect { described_class.call(event: event, from: "not-a-date") }.to raise_error(described_class::InvalidFilter)
    expect {
      described_class.call(event: event, from: "2027-01-30T15:00", to: "2027-01-30T10:00")
    }.to raise_error(described_class::InvalidFilter)
    expect {
      described_class.call(event: event, from: "2027-01-30T12:00", to: "2027-01-30T12:00")
    }.to raise_error(described_class::InvalidFilter)
  end

  it "reconciles retained proceeds separately from buyer-net drawer cash and fee-bearing card collections across partial refunds and isolated refunds" do
    t1 = guam(2027, 1, 30, 9, 30)
    t2 = guam(2027, 1, 30, 10, 0)

    # 1) Fee-bearing door card sale (2 adults @ $17 + $1.50 fee each = $37 charged, $34 organizer proceeds)
    #    with a partial refund of 1 ticket ($18.50 buyer refund, $17 organizer proceeds refunded, $1.50 fee refunded).
    card_order = create_door_card_sale!(seller: seller_a, location: "Door", ticket_type: adult, quantity: 2, buyer_fee_cents: 150, at: t1)
    card_item = card_order.order_items.sole
    card_refund = create(:refund, order: card_order, payment: card_order.payments.sole, amount_cents: 1850)
    create(:refund_item, refund: card_refund, order_item: card_item, amount_cents: 1850,
      organizer_proceeds_cents: 1700, fee_cents: 150, quantity: 1)
    card_order.tickets.order(:id).first.update_column(:status, Ticket.statuses[:cancelled])
    card_order.update_columns(status: Order.statuses[:partially_refunded], refund_amount_cents: 1850)

    # An isolated payment-scope never-fulfilled second payment + refund on the same card order must be excluded by Refund.on_sale!
    card_order.update_column(:fulfilled_by_payment_id, card_order.payments.sole.id)
    duplicate_payment = create(:payment, :succeeded, order: card_order, provider: "stripe", amount_cents: 3700)
    create(:refund, order: card_order, payment: duplicate_payment, amount_cents: 3700)

    # 2) Cash order with organizer-absorbed fee (buyer paid $17.00 cash, organizer proceeds $15.50, HåfaPass fee $1.50)
    #    so buyer-net cash ($17.00) deliberately differs from organizer-retained cash proceeds ($15.50).
    cash_order = create(:order, :completed, event: event, sold_by: seller_b, source: "box_office",
      payment_method: "door_cash", sales_location: "Deal Depot", fee_policy_snapshot: "organizer_absorbs",
      buyer_fee_percent_snapshot: 0, subtotal_cents: 1700, service_fee_cents: 0, organizer_fee_cents: 150,
      total_cents: 1700, completed_at: t2)
    cash_item = create(:order_item, order: cash_order, ticket_type: adult, name: adult.name,
      unit_price_cents: 1700, quantity: 1, subtotal_cents: 1700, fee_cents: 0,
      organizer_fee_cents: 150, organizer_proceeds_cents: 1550)
    create(:payment, :succeeded, order: cash_order, provider: "door_cash", amount_cents: 1700)
    create(:ticket, event: event, order: cash_order, order_item: cash_item, ticket_type: adult)

    report = described_class.call(event: event)
    expect(report[:totals]).to include(
      cash_cents: 1700,
      cash_proceeds_cents: 1550,
      card_gross_cents: 3700,
      card_refunded_cents: 1850,
      card_cents: 1850,
      card_proceeds_cents: 1700,
      total_cents: 3550,
      organizer_proceeds_cents: 3250
    )

    statement = PayoutStatement.call(event: event, at: guam(2027, 1, 30, 19, 0))
    expect(statement[:reconciles]).to be(true)
    expect(statement[:contradictions]).to eq([])
    # Settlement's door_cash_cents equals retained cash proceeds ($15.50), while drawer cash_cents is $17.00
    expect(statement[:totals][:door_cash_cents]).to eq(1550)
    expect(statement[:box_office_breakdown][:totals][:cash_proceeds_cents]).to eq(1550)
    expect(statement[:box_office_breakdown][:totals][:cash_cents]).to eq(1700)
    expect(statement[:box_office_breakdown][:totals][:card_cents]).to eq(1850)
    expect(statement[:box_office_breakdown][:totals][:card_proceeds_cents]).to eq(1700)
    expect_statement_to_reconcile(statement, event)
  end
end

RSpec.describe "PayoutStatement and DrawerReport repeatable-read snapshot", :non_transactional do
  self.use_transactional_tests = false

  before do
    raise "Concurrency tests require PostgreSQL test" unless Rails.env.test? &&
      ActiveRecord::Base.connection.adapter_name == "PostgreSQL"

    clean_data
    allow(EmailService).to receive(:send_order_confirmation_async)
  end

  after { clean_data }

  def clean_data
    ActiveRecord::Base.connection_pool.with_connection do |connection|
      tables = connection.tables - %w[schema_migrations ar_internal_metadata]
      connection.execute("TRUNCATE #{tables.map { |t| connection.quote_table_name(t) }.join(', ')} RESTART IDENTITY CASCADE")
    end
  end

  it "reads Settlement calculator and DrawerReport in one repeatable-read snapshot even when a live cash sale commits between them" do
    profile = create(:organizer_profile, :verified)
    event = create(:event, :published, organization: profile.organization, organizer_profile: profile,
      starts_at: 1.hour.ago, ends_at: 5.hours.from_now,
      box_office_locations: [{ "name" => "Door", "admits_at_door" => true }])
    adult = create(:ticket_type, event: event, name: "Adult", price_cents: 1700, quantity_available: 100)
    seller = create(:user, first_name: "Ana", last_name: "Cruz")
    create(:organization_membership, organization: profile.organization, user: seller, role: :box_office)
    create(:event_staff_assignment, event: event, user: seller, role: :box_office)

    # Seed one committed cash sale before the statement starts
    Commerce::CashSaleCreator.call(
      event: event, user: seller,
      parameters: { line_items: [{ ticket_type_id: adult.id, quantity: 1 }], payment_method: "door_cash", sales_location: "Door" },
      idempotency_key: "snapshot-seed-1"
    )

    paused = Queue.new
    resume = Queue.new
    allow(Commerce::DrawerReport).to receive(:call).and_wrap_original do |original, **args|
      paused << true
      Timeout.timeout(8) { resume.pop }
      original.call(**args)
    end

    statement = nil
    reader = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        statement = PayoutStatement.call(event: Event.find(event.id), at: 6.hours.from_now)
      end
    end

    Timeout.timeout(8) { paused.pop }

    # Commit a second live cash sale on another PostgreSQL connection while PayoutStatement
    # has already run Settlements::Calculator and is about to run Commerce::DrawerReport.
    writer = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        Commerce::CashSaleCreator.call(
          event: Event.find(event.id), user: User.find(seller.id),
          parameters: { line_items: [{ ticket_type_id: adult.id, quantity: 2 }], payment_method: "door_cash", sales_location: "Door" },
          idempotency_key: "snapshot-interleaved-2"
        )
      end
    end
    Timeout.timeout(8) { writer.join }
    resume << true
    Timeout.timeout(8) { reader.join }

    # Both calculator and drawer report observed the pre-interleave snapshot ($17.00, 1 order).
    expect(statement[:reconciles]).to be(true)
    expect(statement[:contradictions]).to eq([])
    expect(statement[:totals][:door_cash_cents]).to eq(1700)
    expect(statement[:box_office_breakdown][:totals][:orders_count]).to eq(1)
    expect(statement[:box_office_breakdown][:totals][:cash_cents]).to eq(1700)
    expect(statement[:box_office_breakdown][:totals][:cash_proceeds_cents]).to eq(1700)
  end
end

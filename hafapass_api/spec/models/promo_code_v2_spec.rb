require "rails_helper"

RSpec.describe PromoCode, "codes v2" do
  let(:event) { create(:event, :published) }
  let(:ga) { create(:ticket_type, event: event, name: "GA", price_cents: 2_500) }
  let(:vip) { create(:ticket_type, event: event, name: "VIP", price_cents: 10_000, visibility: "hidden") }

  def lines(*pairs)
    pairs.map { |type, quantity| { ticket_type_id: type.id, unit_price_cents: type.price_cents, quantity: quantity } }
  end

  it "keeps an existing code's defaults: whole-order discount counted in orders" do
    code = create(:promo_code, event: event)
    expect(code).to have_attributes(kind: "promo", discount_scope: "order", usage_unit: "orders", max_per_buyer: nil)
    expect(code.line_discounts(lines([ga, 2], [vip, 1])).sum).to eq(code.calculate_discount(15_000))
    expect(code.units_for(3)).to eq(1)
  end

  it "discounts only its ticket types, spreading a per-order discount over them" do
    code = create(:promo_code, event: event, discount_type: "fixed", discount_value: 1_000)
    code.promo_code_ticket_types.create!(ticket_type: vip)
    code.reload
    expect(code.line_discounts(lines([ga, 2], [vip, 2]))).to eq([0, 1_000])
    expect(code.eligible_ticket_quantity(lines([ga, 2], [vip, 2]))).to eq(2)
  end

  it "takes a per-ticket discount off each eligible ticket, never below its price" do
    fixed = create(:promo_code, event: event, discount_type: "fixed", discount_value: 3_000, discount_scope: "ticket")
    expect(fixed.line_discounts(lines([ga, 2], [vip, 1]))).to eq([5_000, 3_000])
    percent = create(:promo_code, event: event, discount_value: 15, discount_scope: "ticket")
    cheap = create(:ticket_type, event: event, price_cents: 333)
    expect(percent.line_discounts(lines([cheap, 3]))).to eq([150]) # 50¢ per ticket, rounded per ticket
  end

  it "counts tickets when asked and unlocks only hidden types an access code names" do
    access = described_class.new(event: event, code: "VIP", kind: "access", discount_type: "fixed", discount_value: 0,
      usage_unit: "tickets", max_uses: 10)
    expect(access).not_to be_valid
    expect(access.errors[:base]).to include("Choose at least one ticket type for an access code to unlock")
    access.promo_code_ticket_types.build(ticket_type: vip)
    expect(access).to be_valid
    access.save!
    expect(access.unlocks?(vip.id)).to be(true)
    expect(access.unlocks?(ga.id)).to be(false)
    expect(access.units_for(3)).to eq(3)
    expect(access.description).to be_nil

    promo = create(:promo_code, event: event)
    promo.promo_code_ticket_types.create!(ticket_type: vip)
    expect(promo.reload.unlocks?(vip.id)).to be(false)
  end

  it "requires a discount on promo codes and refuses ticket types from another event" do
    expect(build(:promo_code, event: event, discount_value: 0)).not_to be_valid
    other = create(:ticket_type)
    code = build(:promo_code, event: event)
    code.promo_code_ticket_types.build(ticket_type: other)
    expect(code).not_to be_valid
    expect(code.errors[:ticket_types]).to include("must belong to this event")
  end

  it "restricts new codes to link-safe characters" do
    expect(build(:promo_code, event: event, code: "vip 2027")).not_to be_valid
    expect(build(:promo_code, event: event, code: "vip-2027_a")).to be_valid
  end

  it "freezes the usage unit once a redemption exists" do
    code = create(:promo_code, event: event, discount_type: "fixed", discount_value: 100)
    order = create(:order, event: event, promo_code: code)
    code.promo_redemptions.create!(order: order, discount_cents: 100, status: :finalized)
    expect(code.update(usage_unit: "tickets")).to be(false)
    expect(code.errors[:usage_unit]).to include("cannot change after the code has been used")
  end

  it "counts a buyer's units by normalized email or account" do
    code = create(:promo_code, event: event, usage_unit: "tickets", max_per_buyer: 4)
    user = create(:user)
    first = create(:order, event: event, buyer_email: " Fan@Example.com ", promo_code: code)
    second = create(:order, event: event, buyer_email: "other@example.com", user: user, promo_code: code)
    released = create(:order, event: event, buyer_email: "fan@example.com", promo_code: code)
    code.promo_redemptions.create!(order: first, discount_cents: 1, units: 2, status: :finalized)
    code.promo_redemptions.create!(order: second, discount_cents: 1, units: 1, status: :reserved)
    code.promo_redemptions.create!(order: released, discount_cents: 1, units: 5, status: :released)

    expect(code.buyer_units(email: "FAN@example.com")).to eq(2)
    expect(code.buyer_units(email: "fan@example.com", user: user)).to eq(3)
    expect(code.reserved_and_finalized_uses).to eq(3)
  end

  it "counts only the tickets a ticket-counted promo code discounts, but every ticket an access code admits" do
    free = create(:ticket_type, event: event, name: "Kids", price_cents: 0)
    promo = create(:promo_code, event: event, usage_unit: "tickets", discount_value: 10)
    expect(promo.eligible_ticket_quantity(lines([ga, 2], [free, 3]))).to eq(2)
    expect(promo.units_for(promo.eligible_ticket_quantity(lines([free, 3])))).to eq(0)

    access = PromoCode.new(event: event, code: "FAMILY", kind: "access", discount_value: 0, usage_unit: "tickets")
    [vip, free].each { |type| access.promo_code_ticket_types.build(ticket_type: type) }
    access.save!
    expect(access.eligible_ticket_quantity(lines([vip, 1], [free, 3], [ga, 2]))).to eq(4)
  end
end

RSpec.describe TicketType, "visibility" do
  it "is public by default, and switched-off types are never on sale" do
    type = create(:ticket_type)
    expect(type).to be_publicly_listed
    type.update!(visibility: "off")
    expect(type.on_sale?).to be(false)
    expect(type.update(visibility: "secret")).to be(false)
  end
end

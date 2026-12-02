# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Door kit walk-up sign", type: :request do
  let(:profile) { create(:organizer_profile, :verified) }
  let(:organization) { profile.organization }
  let(:owner) { profile.user }
  let(:event) { create(:event, :published, organizer_profile: profile, organization: organization, starts_at: 2.days.from_now) }
  let!(:adult) { create(:ticket_type, event: event, name: "Adult", price_cents: 1000, sort_order: 1) }
  let!(:under_five) { create(:ticket_type, event: event, name: "Under 5", price_cents: 0, sort_order: 2) }
  let!(:door_adult) { create(:ticket_type, event: event, name: "Adult (door)", price_cents: 1200, visibility: "hidden", sort_order: 3) }
  let!(:retired) { create(:ticket_type, event: event, name: "Old price", price_cents: 900, visibility: "off", sort_order: 4) }
  let(:seller) { create(:user) }
  let(:scanner_user) { create(:user) }
  let(:path) { "/api/v1/organizer/events/#{event.id}/door_kit" }

  def org_headers(user)
    auth_headers(user).merge("X-Organization-Id" => organization.id.to_s)
  end

  def access_code(code, types: [door_adult], **attributes)
    promo = PromoCode.new({ event: event, code: code, kind: "access", discount_type: "fixed", discount_value: 0 }.merge(attributes))
    types.each { |type| promo.promo_code_ticket_types.build(ticket_type: type) }
    promo.save!
    promo
  end

  before do
    create(:organization_membership, organization: organization, user: seller, role: :box_office)
    create(:event_staff_assignment, event: event, user: seller, role: :box_office)
    create(:organization_membership, organization: organization, user: scanner_user, role: :scanner)
    create(:event_staff_assignment, event: event, user: scanner_user, role: :scanner)
  end

  it "lists public prices and only usable, non-bulk access codes" do
    access_code("DOOR")
    access_code("USEDUP", max_uses: 1, current_uses: 1)
    access_code("LATE", starts_at: 2.days.ago, expires_at: 1.hour.ago)
    access_code("OFF", active: false)
    access_code("BULK-1", batch_id: "batch-1")
    access_code("RETIRED", types: [retired])
    create(:promo_code, event: event, code: "TENOFF")

    get path, headers: org_headers(owner)
    expect(response).to have_http_status(:ok)
    body = response.parsed_body
    expect(body.fetch("public_url")).to eq(PublicSiteUrl.event(event))
    expect(body.dig("event", "title")).to eq(event.title)
    expect(body.fetch("ticket_types").map { |type| type["name"] }).to eq(["Adult", "Under 5"])
    expect(body.fetch("ticket_types").first).to include("price_cents" => 1000, "all_in_price_cents" => be >= 1000)
    expect(body.fetch("can_manage_codes")).to be(true)
    expect(body.fetch("access_codes").map { |code| code["code"] }).to eq(["DOOR"])
    expect(body.dig("access_codes", 0, "ticket_types").map { |type| type["name"] }).to eq(["Adult (door)"])
  end

  it "skips codes whose ticket types are sold out or paused, and labels discounted codes" do
    sold_out = create(:ticket_type, event: event, name: "Door (sold out)", price_cents: 1200, visibility: "hidden",
      quantity_available: 2, quantity_sold: 2)
    paused = create(:ticket_type, event: event, name: "Door (paused)", price_cents: 1200, visibility: "hidden",
      sales_paused_at: 1.hour.ago)
    access_code("SOLDOUT", types: [sold_out])
    access_code("PAUSED", types: [paused])
    access_code("HALF", discount_type: "percentage", discount_value: 50, discount_scope: "ticket")

    get path, headers: org_headers(owner)
    codes = response.parsed_body.fetch("access_codes")
    expect(codes.map { |code| code["code"] }).to eq(["HALF"])
    expect(codes.sole).to include("discounts" => true, "discount_label" => "50% off each ticket")
    expect(codes.sole.dig("ticket_types", 0, "price_cents")).to eq(1200)
  end

  it "reports when sales are paused so the sign does not tell people to buy" do
    event.update!(sales_suspended_at: Time.current, sales_suspension_reason: "Weather")
    get path, headers: org_headers(owner)
    expect(response.parsed_body.fetch("sales_status")).to include("on_sale" => false, "reason" => "sales_paused")
  end

  it "gives box office staff the sign without access codes, and refuses door scanners" do
    access_code("DOOR")
    get path, headers: org_headers(seller)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to include("can_manage_codes" => false, "access_codes" => [])

    get path, headers: org_headers(scanner_user)
    expect(response).to have_http_status(:forbidden)
  end
end

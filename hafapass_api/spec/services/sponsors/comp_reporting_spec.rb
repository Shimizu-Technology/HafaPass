# frozen_string_literal: true

require "rails_helper"

# A sponsor comp carries a face-value snapshot but is a $0 order. Every report
# puts it in the one comp channel and keeps the snapshot out of money totals.
RSpec.describe "Sponsor comp reporting" do
  let(:actor) { create(:user) }
  let(:profile) { create(:organizer_profile, :verified) }
  let(:event) do
    create(:event, :published, organizer_profile: profile, organization: profile.organization,
      starts_at: 1.hour.ago, ends_at: 5.hours.from_now, max_capacity: 20)
  end
  let(:organization) { event.organization }
  let(:type) { create(:ticket_type, event: event, name: "Courtside", price_cents: 4000, quantity_available: 20) }
  let(:package) do
    organization.sponsor_packages.create!(name: "Courtside package", sponsor: organization.sponsors.create!(name: "Sponsor"),
      event: event, claim_deadline_at: 1.day.from_now)
  end
  let!(:order) do
    create(:organization_membership, organization: organization, user: actor, role: :manager)
    allow(Sponsors::PackageManager).to receive(:linking_enabled?).and_return(true)
    create(:pricing_tier, :time_based, ticket_type: type, name: "Early", price_cents: 3500)
    hold = type.inventory_allocations.build
    InventoryAllocationManager.new(hold).save!(name: "Sponsor block", purpose: "sponsor", quantity: 4)
    Sponsors::PackageManager.new(package, actor: actor).link!(hold)
    Sponsors::PackageManager.new(package.reload, actor: actor).open!
    Sponsors::CompIssuer.call(package: package.reload, actor: actor, idempotency_key: "report",
      recipients: [{ name: "Ana Cruz", email: "ana@example.test", lines: [{ allocation_id: hold.id, quantity: 2 }] }]).orders.sole
  end

  it "stamps a nonzero face value on a $0 sponsor comp" do
    expect(order).to have_attributes(source: "sponsor_comp", total_cents: 0, subtotal_cents: 0)
    expect(order.order_items.sole.face_value_cents).to eq(3500)
    expect(order.tickets.sum(:face_value_cents)).to eq(7000)
  end

  it "counts it as a comp, not an online sale, in the night summary" do
    summary = EventNightSummary.call(event: event, amounts: true, counts: true)
    channels = summary[:channels].index_by { |row| row[:key] }

    expect(channels.fetch("comps")).to include(orders_count: 1, tickets_count: 2, gross_cents: 0, net_cents: 0)
    expect(channels.fetch("online")).to include(orders_count: 0, tickets_count: 0)
    expect(summary[:channel_totals]).to include(gross_cents: 0, net_cents: 0)
  end

  it "reports a sponsor comp admission with comps, apart from an online admission" do
    scanner = create(:user)
    create(:organization_membership, organization: organization, user: scanner, role: :scanner)
    create(:event_staff_assignment, event: event, user: scanner, role: :scanner)
    online, online_item, = record_card_sale!(event, ticket_type: type, quantity: 1)
    online_ticket = create(:ticket, order: online, ticket_type: type, order_item: online_item)
    device = Admissions::DeviceRegistrar.call(event: event, user: scanner, identifier: "gate-1", name: "Gate")
    manifest = Admissions::ManifestBuilder.call(event: event, actor: scanner)
    admit = lambda do |ticket, sequence|
      Admissions::Reconciler.call(device: device, actor: scanner, actions: [{
        action_uuid: SecureRandom.uuid, sequence: sequence, kind: "admit", source: "online", ticket_id: ticket.id,
        credential_hash: Digest::SHA256.hexdigest(ticket.scan_credential), manifest_version: manifest.version,
        occurred_at: Time.current.iso8601
      }]).sole.action
    end
    expect(admit.call(order.tickets.order(:id).first, 1)).to be_result_accepted
    expect(admit.call(online_ticket, 2)).to be_result_accepted

    check_ins = EventNightSummary.call(event: event, amounts: true, counts: true)[:check_ins]

    expect(check_ins).to include(admitted_count: 2, guest_list_admitted_count: 1, online_admitted_count: 1,
      door_sold_admitted_count: 0)
  end

  it "exports it in the comp channel with no money" do
    row = FinanceExports.each_order_row([event]).to_a.sole

    expect(row).to include(channel: "guest_list", subtotal: 0, organizer_proceeds: 0, net_organizer_proceeds: 0,
      service_fee_paid_by_buyer: 0, ticket_count: 2)
    expect(FinanceExports.order_csv_values(row)).not_to include("35.00", "70.00")
  end

  it "filters and charts it with comps in organizer sales reports" do
    expect(EventReportingService.filter_channel(event.orders, "online")).to be_empty
    expect(EventReportingService.filter_channel(event.orders, "guest_list")).to contain_exactly(order)

    channels = EventSalesAnalytics.call(event)[:sales_by_channel].index_by { |row| row[:channel] }
    expect(channels.fetch("guest_list")).to include(orders: 1, tickets: 2, amount_cents: 0)
    expect(channels.fetch("online")).to include(orders: 0, tickets: 0, amount_cents: 0)

    comps = OrganizerSalesQuery.new(event: event, params: { "channel" => "guest_list", "view" => "tickets" }, attendee_access: true)
    online = OrganizerSalesQuery.new(event: event, params: { "channel" => "online", "view" => "tickets" }, attendee_access: true)
    expect(comps.count).to eq(2)
    expect(online.count).to eq(0)
  end

  it "adds nothing to the settlement statement" do
    attributes = Settlements::Calculator.call(event).attributes

    expect(attributes).to include(gross_cents: 0, discount_cents: 0, net_cents: 0, platform_fee_cents: 0,
      organizer_proceeds_cents: 0, payable_cents: 0)
  end
end

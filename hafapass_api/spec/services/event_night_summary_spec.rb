# frozen_string_literal: true

require "rails_helper"
require "csv"

# A door-heavy night: online card sales, a door card link sale, door cash with
# sell-and-admit, a $0 under-5 ticket, a comp, an undone sale, a cash refund
# and an online refund. The summary must agree to the cent with the drawer
# report and the payout statement, computed separately.
RSpec.describe EventNightSummary, type: :request do
  let(:profile) { create(:organizer_profile, :verified) }
  let(:organization) { profile.organization }
  let(:owner) { profile.user }
  let(:event) do
    create(:event, :published, organizer_profile: profile, organization: organization,
      starts_at: 1.hour.ago, ends_at: 5.hours.from_now, re_entry_mode: "exit_scan",
      box_office_locations: ["Door", "Gate B"])
  end
  let!(:adult) { create(:ticket_type, event: event, name: "Adult", price_cents: 1700, quantity_available: 100) }
  let!(:child) { create(:ticket_type, event: event, name: "Child", price_cents: 1200, quantity_available: 100) }
  let!(:under_five) { create(:ticket_type, event: event, name: "Under 5", price_cents: 0, quantity_available: 100) }
  let!(:guest) { create(:ticket_type, event: event, name: "Guest", price_cents: 0, quantity_available: 20) }

  let(:seller_a) { create(:user, first_name: "Ana", last_name: "Cruz") }
  let(:seller_b) { create(:user, first_name: "Ben", last_name: "Santos") }
  let(:scanner_user) { create(:user, first_name: "Sam", last_name: "Reyes") }
  let(:finance_user) { create(:user, first_name: "Faye", last_name: "Lim") }

  def org_headers(user)
    auth_headers(user).merge("X-Organization-Id" => organization.id.to_s)
  end

  def cash_sale(user, items, location:, admit_now: true)
    Commerce::CashSaleCreator.call(event: event, user: user,
      parameters: { line_items: items, payment_method: "door_cash", admit_now: admit_now, sales_location: location },
      idempotency_key: "night-#{SecureRandom.hex(6)}").order
  end

  def scan(ticket, kind: "admit", sequence:)
    Admissions::Reconciler.call(device: @device, actor: scanner_user, actions: [{
      action_uuid: SecureRandom.uuid, sequence: sequence, kind: kind, source: "online", ticket_id: ticket.id,
      credential_hash: Digest::SHA256.hexdigest(ticket.scan_credential), manifest_version: @manifest.version,
      occurred_at: Time.current.iso8601
    }]).sole.action
  end

  before do
    allow(EmailService).to receive(:send_order_confirmation_async)
    allow(EmailService).to receive(:send_refund_notification_async)
    allow(StripeService).to receive(:refund_payment).and_raise("No provider refunds in this spec")
    [seller_a, seller_b].each do |user|
      create(:organization_membership, organization: organization, user: user, role: :box_office)
      create(:event_staff_assignment, event: event, user: user, role: :box_office)
    end
    create(:organization_membership, organization: organization, user: scanner_user, role: :scanner)
    create(:event_staff_assignment, event: event, user: scanner_user, role: :scanner)
    create(:organization_membership, organization: organization, user: finance_user, role: :finance)

    # Online card: two adults, one scanned, exits and comes back in.
    online, online_item, = record_card_sale!(event, ticket_type: adult, quantity: 2, buyer_fee_cents: 100,
      processing_fee_cents: 120)
    @online_tickets = Array.new(2) { create(:ticket, order: online, ticket_type: adult, order_item: online_item) }
    # Online card refunded in full.
    refunded, refunded_item, refunded_capture = record_card_sale!(event, ticket_type: child, quantity: 1,
      buyer_fee_cents: 100, processing_fee_cents: 50)
    create(:ticket, :cancelled, order: refunded, ticket_type: child, order_item: refunded_item)
    record_card_refund!(refunded, refunded_item, refunded_capture, proceeds_cents: 1200, fee_cents: 100)
    # Door card through a Stripe payment link.
    link, link_item, = record_card_sale!(event, ticket_type: adult, quantity: 1, buyer_fee_cents: 0, processing_fee_cents: 80)
    link.update_columns(source: "box_office", payment_method: "door_card_link", sold_by_id: seller_b.id, sales_location: "Gate B")
    create(:ticket, order: link, ticket_type: adult, order_item: link_item)
    # Comp from the guest list.
    comp = create(:order, event: event, source: "guest_list", subtotal_cents: 0, service_fee_cents: 0, total_cents: 0)
    comp_item = create(:order_item, order: comp, ticket_type: guest, name: "Guest", unit_price_cents: 0, quantity: 1,
      subtotal_cents: 0, fee_cents: 0, organizer_proceeds_cents: 0)
    create(:ticket, order: comp, ticket_type: guest, order_item: comp_item)

    # Door cash: two adults and an under-5 sold and admitted together.
    @family = cash_sale(seller_a, [{ ticket_type_id: adult.id, quantity: 2 }, { ticket_type_id: under_five.id, quantity: 1 }],
      location: "Door")
    # Wrong ticket type: sold, then undone by the seller.
    mistake = cash_sale(seller_a, [{ ticket_type_id: child.id, quantity: 1 }], location: "Door")
    Commerce::BoxOfficeSaleVoid.call(event: event, user: seller_a, order_id: mistake.id)
    # Sold for later entry, then $5 handed back by a manager.
    later = cash_sale(seller_b, [{ ticket_type_id: adult.id, quantity: 1 }], location: "Gate B", admit_now: false)
    Commerce::RefundCreator.call(order: later, amount_cents: 500, reason: "Senior discount at the door", requested_by: owner,
      idempotency_key: "night-partial", organizer_initiated: true,
      cash_return: { reference: "Gate B drawer", returned_at: Time.current.utc.iso8601(6) })

    @device = Admissions::DeviceRegistrar.call(event: event, user: scanner_user, identifier: "gate-1", name: "Gate")
    @manifest = Admissions::ManifestBuilder.call(event: event, actor: scanner_user)
    expect(scan(@online_tickets.first, sequence: 1)).to be_result_accepted
    expect(scan(@online_tickets.first, kind: "exit", sequence: 2)).to be_result_accepted
    expect(scan(@online_tickets.first, sequence: 3)).to have_attributes(result: "accepted", reason_code: "re_entered")
  end

  it "groups the night by channel, type, seller and check-in, and reconciles to the cent" do
    summary = described_class.call(event: event, amounts: true, counts: true)

    channels = summary[:channels].index_by { |row| row[:key] }
    expect(channels["online"]).to include(orders_count: 2, tickets_count: 2, gross_cents: 4900, refunded_cents: 1300, net_cents: 3600)
    expect(channels["door_card"]).to include(orders_count: 1, tickets_count: 1, gross_cents: 1700, refunded_cents: 0, net_cents: 1700)
    expect(channels["door_cash"]).to include(orders_count: 3, tickets_count: 4, gross_cents: 6300, refunded_cents: 1700, net_cents: 4600)
    expect(channels["comps"]).to include(orders_count: 1, tickets_count: 1, gross_cents: 0, net_cents: 0)
    expect(summary[:channel_totals]).to include(orders_count: 7, tickets_count: 8, net_cents: 9900)

    types = summary[:ticket_types].index_by { |row| row[:name] }
    expect(types["Adult"]).to include(sold_count: 6, active_count: 6, free: false, gross_cents: 10_200)
    expect(types["Child"]).to include(sold_count: 2, active_count: 0)
    expect(types["Under 5"]).to include(sold_count: 1, active_count: 1, free: true, gross_cents: 0)
    expect(types["Guest"]).to include(sold_count: 1, active_count: 1, free: true)

    expect(summary[:check_ins]).to eq(admitted_count: 4, door_sold_admitted_count: 3, online_admitted_count: 1,
      guest_list_admitted_count: 0, re_entry_count: 1)
    expect(summary[:refunds]).to eq(refunds_count: 2, voids_count: 1, refunded_cents: 1800, voided_cents: 1200)

    sellers = summary[:drawer][:by_seller].index_by { |row| row[:seller_name] }
    expect(sellers.transform_values { |row| row[:cash_cents] }).to eq("Ana Cruz" => 3400, "Ben Santos" => 1200)
    locations = summary[:drawer][:by_location].index_by { |row| row[:location] }
    expect(locations.transform_values { |row| row[:cash_cents] }).to eq("Door" => 3400, "Gate B" => 1200)

    # Cross-check against the drawer report and payout statement on their own.
    drawer = Commerce::DrawerReport.call(event: event)
    statement = PayoutStatement.call(event: event)
    expect(channels["door_cash"][:net_cents]).to eq(drawer[:totals][:cash_cents])
    expect(channels["door_card"][:net_cents]).to eq(drawer[:totals][:card_cents])
    expect(channels["door_cash"][:tickets_count] + channels["door_card"][:tickets_count]).to eq(drawer[:totals][:tickets_count])
    expect(summary[:drawer][:by_seller]).to eq(drawer[:by_seller])
    expect(summary[:drawer][:totals]).to eq(drawer[:totals])
    expect(summary[:payout][:door_cash_cents]).to eq(statement[:totals][:door_cash_cents])
    expect(summary[:payout][:door_cash_cents]).to eq(drawer[:totals][:cash_proceeds_cents])
    expect(summary[:payout][:net_proceeds_cents]).to eq(statement[:totals][:net_proceeds_cents])
    expect(summary[:payout][:still_to_come_cents]).to eq(statement[:totals][:still_to_come_cents])
    expect(summary[:channel_totals][:net_cents]).to eq(Settlements::Calculator.call(event).attributes[:net_cents])
    expect(summary[:ticket_types].sum { |row| row[:gross_cents] }).to eq(statement[:sales_by_ticket].sum { |row| row[:gross_cents] })
    expect(statement[:reconciles]).to be(true)
    expect(summary[:reconciliation].values).to all(include(matches: true))
    expect(summary[:reconciles]).to be(true)
  end

  it "serves counts to box office staff, money to finance, and nothing to door scanners" do
    get "/api/v1/organizer/events/#{event.id}/night_summary", headers: org_headers(seller_a)
    expect(response).to have_http_status(:ok)
    body = response.parsed_body
    expect(body).to include("includes_amounts" => false, "includes_counts" => true)
    expect(body.keys).not_to include("drawer", "payout", "reconciles")
    expect(body.fetch("channels").first.keys).not_to include("gross_cents", "net_cents")
    expect(body.fetch("ticket_types").first.keys).not_to include("gross_cents")
    expect(body.fetch("refunds").keys).not_to include("refunded_cents")
    expect(body.dig("check_ins", "door_sold_admitted_count")).to eq(3)

    get "/api/v1/organizer/events/#{event.id}/night_summary", headers: org_headers(finance_user)
    expect(response).to have_http_status(:ok)
    body = response.parsed_body
    expect(body).to include("includes_amounts" => true, "includes_counts" => false, "reconciles" => true)
    expect(body.keys).not_to include("check_ins")

    get "/api/v1/organizer/events/#{event.id}/night_summary", headers: org_headers(scanner_user)
    expect(response).to have_http_status(:forbidden)
  end

  it "exports a CSV and records the export" do
    get "/api/v1/organizer/events/#{event.id}/night_summary/export", headers: org_headers(owner)
    expect(response).to have_http_status(:ok)
    rows = CSV.parse(response.body.delete_prefix("﻿"))
    expect(rows.first).to eq(EventNightSummary::CSV_HEADER)
    expect(rows).to include(["Tickets by channel", "Door cash", "4", "46.00", "3 orders · gross 63.00 · refunded 17.00"])
    expect(rows).to include(["Cash expected by seller", "Ana Cruz", "2", "34.00", ""])
    expect(rows).to include(["Check-ins", "Door-sold tickets admitted", "3", "", ""])
    expect(rows).to include(["Payout", "Reconciles with drawer report and payout statement", "", "", "Yes"])
    audit = AuditLog.find_by!(action: "event.night_summary_exported", event_id: event.id)
    expect(audit.metadata).to include("scope" => "full", "row_count" => rows.size - 1)
  end

  it "keeps accurate sold/active counts and order history across A -> B -> C chains, multi-qty items, terminal cancellations, passes, and unrelated events" do
    allow(Sponsors::PackageManager).to receive(:linking_enabled?).and_return(true)

    comp_type = create(:ticket_type, event: event, name: "Sponsor VIP", price_cents: 5000, quantity_available: 10)
    vip_hold = comp_type.inventory_allocations.build
    InventoryAllocationManager.new(vip_hold).save!(name: "VIP block", purpose: "sponsor", quantity: 5)

    pass_type = create(:ticket_type, event: event, name: "Sponsor Pass", price_cents: 9000,
      quantity_available: 10, is_pass: true)
    night_event = create(:event, :published, organizer_profile: profile, organization: organization,
      starts_at: 1.day.from_now, ends_at: 1.day.from_now + 3.hours, max_capacity: 20)
    TicketTypeIncludedEvent.create!(ticket_type: pass_type, included_event: night_event)
    pass_hold = pass_type.inventory_allocations.build
    InventoryAllocationManager.new(pass_hold).save!(name: "Pass block", purpose: "sponsor", quantity: 2)

    # Unrelated event with its own sponsor comp correction to verify zero cross-event leakage.
    other_event = create(:event, :published, organizer_profile: profile, organization: organization,
      starts_at: 2.days.from_now, ends_at: 2.days.from_now + 3.hours, max_capacity: 20)
    other_type = create(:ticket_type, event: other_event, name: "Other VIP", price_cents: 4000, quantity_available: 10)
    other_hold = other_type.inventory_allocations.build
    InventoryAllocationManager.new(other_hold).save!(name: "Other block", purpose: "sponsor", quantity: 2)

    sponsor = organization.sponsors.create!(name: "Summary Sponsor")
    package = organization.sponsor_packages.create!(name: "VIP Pkg", sponsor: sponsor, event: event,
      claim_deadline_at: 2.days.from_now.change(usec: 0))
    Sponsors::PackageManager.new(package, actor: owner).link!(vip_hold)
    Sponsors::PackageManager.new(package.reload, actor: owner).link!(pass_hold)
    Sponsors::PackageManager.new(package.reload, actor: owner).open!

    other_package = organization.sponsor_packages.create!(name: "Other Pkg", sponsor: sponsor, event: other_event,
      claim_deadline_at: 2.days.from_now.change(usec: 0))
    Sponsors::PackageManager.new(other_package, actor: owner).link!(other_hold)
    Sponsors::PackageManager.new(other_package.reload, actor: owner).open!

    # 1) Linked A -> B -> C chain (1 unit)
    chain_order = Sponsors::CompIssuer.call(package: package.reload, actor: owner, idempotency_key: "sum-chain-a",
      recipients: [{ name: "Chain A", email: "chain-a@example.test",
        lines: [{ allocation_id: vip_hold.id, quantity: 1 }] }]).orders.sole
    ticket_a = chain_order.tickets.where(parent_ticket_id: nil).sole
    order_b = Sponsors::CorrectComp.call(package: package.reload, ticket: ticket_a, actor: owner,
      idempotency_key: "sum-chain-ab", recipient: { name: "Chain B", email: "chain-b@example.test" }).replacement_order
    ticket_b = order_b.tickets.where(parent_ticket_id: nil).sole
    order_c = Sponsors::CorrectComp.call(package: package.reload, ticket: ticket_b, actor: owner,
      idempotency_key: "sum-chain-bc", recipient: { name: "Chain C", email: "chain-c@example.test" }).replacement_order
    ticket_c = order_c.tickets.where(parent_ticket_id: nil).sole

    # 2) Order item with quantity > 1 (quantity: 3) where 1 of the 3 roots is corrected
    multi_order = Sponsors::CompIssuer.call(package: package.reload, actor: owner, idempotency_key: "sum-multi-3",
      recipients: [{ name: "Multi Guest", email: "multi@example.test",
        lines: [{ allocation_id: vip_hold.id, quantity: 3 }] }]).orders.sole
    multi_root_1 = multi_order.tickets.where(parent_ticket_id: nil).order(:id).first
    Sponsors::CorrectComp.call(package: package.reload, ticket: multi_root_1, actor: owner,
      idempotency_key: "sum-multi-correct", recipient: { name: "Multi Replacement", email: "multirepl@example.test" })

    # 3) Pass comp correction
    pass_order = Sponsors::CompIssuer.call(package: package.reload, actor: owner, idempotency_key: "sum-pass-1",
      recipients: [{ name: "Pass A", email: "passa@example.test",
        lines: [{ allocation_id: pass_hold.id, quantity: 1 }] }]).orders.sole
    pass_root = pass_order.tickets.where(parent_ticket_id: nil).sole
    Sponsors::CorrectComp.call(package: package.reload, ticket: pass_root, actor: owner,
      idempotency_key: "sum-pass-correct", recipient: { name: "Pass B", email: "passb@example.test" })

    # 4) Unrelated event correction
    other_order = Sponsors::CompIssuer.call(package: other_package.reload, actor: owner, idempotency_key: "sum-other-1",
      recipients: [{ name: "Other A", email: "othera@example.test",
        lines: [{ allocation_id: other_hold.id, quantity: 1 }] }]).orders.sole
    other_root = other_order.tickets.where(parent_ticket_id: nil).sole
    Sponsors::CorrectComp.call(package: other_package.reload, ticket: other_root, actor: owner,
      idempotency_key: "sum-other-correct", recipient: { name: "Other B", email: "otherb@example.test" })

    # Before terminal cancellation of C: A->B->C contributes 1 sold / 1 active, multi-qty contributes 3 sold / 3 active
    before_cancel = described_class.call(event: event, amounts: true, counts: true)
    expect(before_cancel[:ticket_types].find { |row| row[:name] == "Sponsor VIP" }).to include(sold_count: 4, active_count: 4)
    expect(before_cancel[:ticket_types].find { |row| row[:name] == "Sponsor Pass" }).to include(sold_count: 1, active_count: 1)
    # Channel order history preserves ALL settled orders: 1 baseline guest_list + 3 chain (A,B,C) + 2 multi + 2 pass = 8
    expect(before_cancel[:channels].find { |row| row[:key] == "comps" }[:orders_count]).to eq(8)

    # Ordinary cancellation of terminal replacement C cancels order_c, dropping A->B->C to 0 sold / 0 active
    Commerce::FreeTicketCancellation.call(
      order: order_c,
      tickets: [ticket_c],
      actor: owner,
      reason: "Guest could not attend",
      idempotency_key: "sum-cancel-c"
    )

    summary = described_class.call(event: event, amounts: true, counts: true)

    # Sponsor VIP: 0 from cancelled A->B->C + 3 from multi-qty (all 3 active, 3 sold)
    vip_row = summary[:ticket_types].find { |row| row[:name] == "Sponsor VIP" }
    expect(vip_row).to include(sold_count: 3, active_count: 3)

    # Sponsor Pass: 1 sold, 1 active
    pass_row = summary[:ticket_types].find { |row| row[:name] == "Sponsor Pass" }
    expect(pass_row).to include(sold_count: 1, active_count: 1)

    # Unrelated ticket types on the same event remain unaffected
    child_row = summary[:ticket_types].find { |row| row[:name] == "Child" }
    expect(child_row).to include(sold_count: 2, active_count: 0)
    guest_row = summary[:ticket_types].find { |row| row[:name] == "Guest" }
    expect(guest_row).to include(sold_count: 1, active_count: 1)

    # Settled order history after order_c is cancelled: 7 settled orders (A and B remain in history)
    comp_channel = summary[:channels].find { |row| row[:key] == "comps" }
    expect(comp_channel[:orders_count]).to eq(7)

    # Unrelated event has its own exact count (1 sold, 1 active, 2 orders in history)
    other_summary = described_class.call(event: other_event, amounts: true, counts: true)
    other_row = other_summary[:ticket_types].find { |row| row[:name] == "Other VIP" }
    expect(other_row).to include(sold_count: 1, active_count: 1)
    expect(other_summary[:channels].find { |row| row[:key] == "comps" }[:orders_count]).to eq(2)
  end
end

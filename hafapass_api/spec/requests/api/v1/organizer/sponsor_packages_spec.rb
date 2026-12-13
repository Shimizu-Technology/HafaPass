# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Organizer sponsor packages", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:user) { create(:user, :organizer) }
  let(:profile) { create(:organizer_profile, user: user) }
  let(:event) { create(:event, :published, organizer_profile: profile, max_capacity: 4) }
  let(:type) { create(:ticket_type, :free, event: event, quantity_available: 4) }
  let(:organization) { event.organization }
  let(:headers) { auth_headers(user).merge("X-Organization-Id" => organization.id.to_s) }
  let(:sponsor) { organization.sponsors.create!(name: "Example Sponsor") }
  let(:deadline) { 1.day.from_now.change(usec: 0) }
  let(:packages_url) { "/api/v1/organizer/sponsor_packages" }
  let(:guest_url) { "/api/v1/organizer/events/#{event.id}/guest_list" }
  let(:hold_url) { "/api/v1/organizer/events/#{event.id}/inventory_allocations" }

  before do
    allow(Sponsors::PackageManager).to receive(:linking_enabled?).and_return(true)
  end

  def package_for(**scope)
    organization.sponsor_packages.create!({ name: "Example package", sponsor: sponsor,
      claim_deadline_at: deadline }.merge(scope))
  end

  def hold_for(ticket_type = type, **attributes)
    allocation = ticket_type.inventory_allocations.build
    InventoryAllocationManager.new(allocation).save!({ name: "Sponsor block", purpose: "sponsor", quantity: 4 }.merge(attributes))
    allocation
  end

  it "creates a private sponsor and standalone package with the authorized organization only" do
    other = create(:event, :published)
    post "/api/v1/organizer/sponsors", headers: headers, params: {
      name: "Community sponsor", contact_name: "Fixture Contact", contact_email: "demo@example.invalid",
      tier: "Gold", agreement_reference: "DEMO", organization_id: other.organization_id
    }
    expect(response).to have_http_status(:created)
    created = Sponsor.find(response.parsed_body.fetch("id"))
    expect(created.organization).to eq(organization)
    log = AuditLog.find_by!(auditable: created, action: "sponsor.created")
    expect(log.after_data).not_to have_key("contact_email")
    expect(log.after_data).not_to have_key("name")

    post packages_url, headers: headers, params: { name: "Cross-org", sponsor_id: created.id,
      event_id: other.id, claim_deadline_at: deadline.iso8601 }
    expect(response).to have_http_status(:not_found)
    post packages_url, headers: headers, params: { name: "Fixture seats", sponsor_id: created.id,
      event_id: event.id, claim_deadline_at: deadline.iso8601, state: "open" }
    expect(response).to have_http_status(:created)
    package = SponsorPackage.find(response.parsed_body.fetch("id"))
    expect(package).to have_attributes(organization: organization, event: event, state: "draft")
  end

  it "requires inventory permission and scopes package and assignment data across organizations" do
    package = package_for(event: event)
    finance = create(:user)
    create(:organization_membership, organization: organization, user: finance, role: :finance)
    get "#{packages_url}/#{package.id}", headers: auth_headers(finance).merge("X-Organization-Id" => organization.id.to_s)
    expect(response).to have_http_status(:forbidden)
    post "#{packages_url}/#{package.id}/open", headers: auth_headers(finance).merge("X-Organization-Id" => organization.id.to_s)
    expect(response).to have_http_status(:forbidden)

    other = create(:event, :published)
    foreign = other.organization.sponsor_packages.create!(sponsor: other.organization.sponsors.create!(name: "Outside"),
      name: "Outside package", event: other, claim_deadline_at: deadline)
    get "#{packages_url}/#{foreign.id}", headers: headers
    expect(response).to have_http_status(:not_found)
  end

  it "links series holds, enforces the last line, and reopens only unassigned stock that was never released" do
    series = create(:event_series, organization: organization)
    series.event_series_memberships.create!(event: event, role: :regular_night, position: 0)
    next_night = create(:event, :published, organizer_profile: profile, max_capacity: 4)
    series.event_series_memberships.create!(event: next_night, role: :championship_night, position: 1)
    package = package_for(event_series: series)
    path = "#{packages_url}/#{package.id}"
    hold = hold_for
    next_hold = hold_for(create(:ticket_type, :free, event: next_night, quantity_available: 4))

    post "#{path}/open", headers: headers
    expect(response).to have_http_status(:unprocessable_entity)
    [hold, next_hold].each do |allocation|
      post "#{path}/lines", headers: headers, params: { allocation_id: allocation.id, auto_release_at: 3.days.from_now }
      expect(response).to have_http_status(:no_content)
      expect(allocation.reload).to have_attributes(sponsor_package_id: package.id, auto_release_at: deadline)
    end
    post "#{path}/open", headers: headers
    expect(response).to have_http_status(:no_content)

    delete "/api/v1/organizer/event_series/#{series.id}/events/#{event.id}", headers: headers
    expect(response).to have_http_status(:unprocessable_entity)
    delete "#{path}/lines/#{next_hold.id}", headers: headers
    expect(response).to have_http_status(:no_content)
    delete "#{path}/lines/#{hold.id}", headers: headers
    expect(response).to have_http_status(:unprocessable_entity)

    post "#{path}/close", headers: headers
    expect(response).to have_http_status(:no_content)
    post "#{path}/lines/#{hold.id}/release", headers: headers, params: { quantity: 3 }
    expect(response).to have_http_status(:no_content)
    post "#{path}/open", headers: headers
    expect(response).to have_http_status(:no_content)
    get path, headers: headers
    expect(response).to have_http_status(:ok)
    expect(response.headers["Cache-Control"]).to eq("no-store")
    expect(response.parsed_body.fetch("lines").sole).to include("quantity" => 4, "released_quantity" => 3, "remaining_quantity" => 1)

    post "#{path}/close", headers: headers
    post "#{path}/lines/#{hold.id}/release", headers: headers
    post "#{path}/open", headers: headers
    expect(response).to have_http_status(:unprocessable_entity)
    expect(hold.reload.released_quantity).to eq(4)
    delete "#{path}/lines/#{hold.id}", headers: headers
    expect(response).to have_http_status(:unprocessable_entity)
    post "#{path}/open", headers: headers
    expect(response).to have_http_status(:unprocessable_entity)
  end

  it "refuses ineligible, already linked, and competing holds and keeps linking off at the release floor" do
    package = package_for(event: event)
    path = "#{packages_url}/#{package.id}"
    original = hold_for(purpose: "comps", quantity: 1)
    hold = hold_for(quantity: 1)
    competing = hold_for(quantity: 1)
    outside_event = create(:event, :published, organizer_profile: profile)
    out = hold_for(create(:ticket_type, :free, event: outside_event))
    [original, out].zip(%i[unprocessable_entity not_found]).each do |allocation, status|
      post "#{path}/lines", headers: headers, params: { allocation_id: allocation.id }
      expect(response).to have_http_status(status)
    end
    allow(Sponsors::PackageManager).to receive(:linking_enabled?).and_return(false)
    post "#{path}/lines", headers: headers, params: { allocation_id: hold.id }
    expect(response).to have_http_status(:unprocessable_entity)
    expect(package.lines).to be_empty
    allow(Sponsors::PackageManager).to receive(:linking_enabled?).and_return(true)
    competing.update_columns(offline_reserved_quantity: 1)
    post "#{path}/lines", headers: headers, params: { allocation_id: competing.id }
    expect(response).to have_http_status(:unprocessable_entity)
    competing.update_columns(offline_reserved_quantity: 0, sales_location: "Demo door")
    post "#{path}/lines", headers: headers, params: { allocation_id: competing.id }
    expect(response).to have_http_status(:unprocessable_entity)
    competing.update_column(:sales_location, nil)
    post "#{path}/lines", headers: headers, params: { allocation_id: hold.id }
    expect(response).to have_http_status(:no_content)

    [hold, competing].each do |allocation|
      post "#{path}/lines", headers: headers, params: { allocation_id: allocation.id }
      expect(response).to have_http_status(:unprocessable_entity)
    end
  end

  it "guards generic writes and supports reducing, cancelling, and late named redemption with linking switched off" do
    package = package_for(event: event)
    hold = hold_for
    manager = Sponsors::PackageManager.new(package, actor: user)
    manager.link!(hold)
    manager.open!
    path = "#{packages_url}/#{package.id}/lines/#{hold.id}/assignments"
    post path, headers: headers, params: { guest_name: "Reserved guest", quantity: 2 }
    expect(response).to have_http_status(:created)
    post path, headers: headers, params: { guest_name: "Other guest", quantity: 1 }
    expect(response).to have_http_status(:created)
    entry, cancelled = hold.guest_list_entries.order(:id).to_a

    patch "#{hold_url}/#{hold.id}", params: { auto_release_at: 3.days.from_now }, headers: headers
    expect(response).to have_http_status(:unprocessable_entity)
    delete "#{hold_url}/#{hold.id}", headers: headers
    expect(response).to have_http_status(:unprocessable_entity)
    post "#{hold_url}/#{hold.id}/release", headers: headers
    expect(response).to have_http_status(:unprocessable_entity)
    post "#{hold_url}/#{hold.id}/issue_comp", headers: headers.merge("Idempotency-Key" => "linked-hold"),
      params: { guest_name: "Generic comp", guest_email: "comp@example.invalid" }
    expect(response).to have_http_status(:unprocessable_entity)
    post guest_url, headers: headers, params: { guest_name: "Generic guest", quantity: 1,
      ticket_type_id: type.id, inventory_allocation_id: hold.id }
    expect(response).to have_http_status(:unprocessable_entity)
    patch "#{guest_url}/#{entry.id}", headers: headers, params: { quantity: 1 }
    expect(response).to have_http_status(:unprocessable_entity)
    delete "#{guest_url}/#{entry.id}", headers: headers
    expect(response).to have_http_status(:unprocessable_entity)
    expect(hold.reload).to have_attributes(auto_release_at: deadline, guest_quantity: 3, released_quantity: 0)

    allow(Sponsors::PackageManager).to receive(:linking_enabled?).and_return(false)
    travel_to(deadline) do
      post path, headers: headers, params: { guest_name: "Too late", quantity: 1 }
      expect(response).to have_http_status(:unprocessable_entity)
      patch "#{path}/#{entry.id}", headers: headers, params: { quantity: 1 }
      expect(response).to have_http_status(:no_content)
      patch "#{path}/#{entry.id}", headers: headers, params: { quantity: 2 }
      expect(response).to have_http_status(:unprocessable_entity)
      delete "#{path}/#{cancelled.id}", headers: headers
      expect(response).to have_http_status(:no_content)
      delete "#{path}/#{cancelled.id}", headers: headers
      expect(response).to have_http_status(:not_found)
      ReleaseInventoryAllocationsJob.perform_now
      post "#{guest_url}/#{entry.id}/redeem", headers: headers
      expect(response).to have_http_status(:ok)
      post "#{guest_url}/#{entry.id}/redeem", headers: headers
      expect(response).to have_http_status(:unprocessable_entity)
      expect(hold.reload).to have_attributes(issued_quantity: 1, released_quantity: 3, guest_quantity: 0)
      expect(type.reload.available_quantity).to eq(3)
      expect(entry.reload.order.tickets.sole.inventory_allocation_id).to eq(hold.id)
    end
  end

  it "lets assigned box_office staff redeem a sponsor-linked guest while denying sponsor package management" do
    series = create(:event_series, organization: organization)
    series.event_series_memberships.create!(event: event, role: :regular_night, position: 0)
    other_night = create(:event, :published, organizer_profile: profile, max_capacity: 4)
    series.event_series_memberships.create!(event: other_night, role: :championship_night, position: 1)
    package = package_for(event_series: series)
    hold = hold_for(quantity: 3)
    other_hold = hold_for(create(:ticket_type, :free, event: other_night, quantity_available: 4))
    unlinked_hold = hold_for(create(:ticket_type, :free, event: event, quantity_available: 1), quantity: 1)
    manager = Sponsors::PackageManager.new(package, actor: user)
    manager.link!(hold)
    manager.link!(other_hold)
    manager.open!
    entry = manager.assign!(hold, guest_name: "Door Guest", quantity: 2)
    other_entry = manager.assign!(hold, guest_name: "Second Guest", quantity: 1)

    box_office_user = create(:user)
    create(:organization_membership, organization: organization, user: box_office_user, role: :box_office)
    create(:event_staff_assignment, organization: organization, event: event, user: box_office_user, role: :box_office)
    box_office_headers = auth_headers(box_office_user).merge("X-Organization-Id" => organization.id.to_s)

    post "#{guest_url}/#{entry.id}/redeem", headers: box_office_headers
    expect(response).to have_http_status(:ok)
    expect(entry.reload).to be_redeemed
    expect(entry.order).to be_completed
    expect(entry.order.tickets.pluck(:inventory_allocation_id)).to eq([hold.id, hold.id])
    expect(hold.reload).to have_attributes(issued_quantity: 2, guest_quantity: 1)

    path = "#{packages_url}/#{package.id}"
    post "/api/v1/organizer/sponsors", headers: box_office_headers, params: { name: "Unauthorized Sponsor" }
    expect(response).to have_http_status(:forbidden)
    post packages_url, headers: box_office_headers, params: {
      name: "Unauthorized Package", sponsor_id: sponsor.id, event_id: event.id, claim_deadline_at: deadline.iso8601
    }
    expect(response).to have_http_status(:forbidden)
    get path, headers: box_office_headers
    expect(response).to have_http_status(:forbidden)
    post "#{path}/lines", headers: box_office_headers, params: { allocation_id: unlinked_hold.id }
    expect(response).to have_http_status(:forbidden)
    patch "#{path}/deadline", headers: box_office_headers, params: { claim_deadline_at: (deadline + 1.day).iso8601 }
    expect(response).to have_http_status(:forbidden)
    post "#{path}/close", headers: box_office_headers
    expect(response).to have_http_status(:forbidden)
    post "#{path}/open", headers: box_office_headers
    expect(response).to have_http_status(:forbidden)
    post "#{path}/lines/#{hold.id}/assignments", headers: box_office_headers, params: { guest_name: "Nope", quantity: 1 }
    expect(response).to have_http_status(:forbidden)
    patch "#{path}/lines/#{hold.id}/assignments/#{other_entry.id}", headers: box_office_headers, params: { quantity: 1 }
    expect(response).to have_http_status(:forbidden)
    delete "#{path}/lines/#{hold.id}/assignments/#{other_entry.id}", headers: box_office_headers
    expect(response).to have_http_status(:forbidden)
    delete "#{path}/lines/#{hold.id}", headers: box_office_headers
    expect(response).to have_http_status(:forbidden)
    patch "#{guest_url}/#{other_entry.id}", headers: box_office_headers, params: { quantity: 1 }
    expect(response).to have_http_status(:forbidden)
    delete "#{guest_url}/#{other_entry.id}", headers: box_office_headers
    expect(response).to have_http_status(:forbidden)

    scanner_user = create(:user)
    create(:organization_membership, organization: organization, user: scanner_user, role: :scanner)
    create(:event_staff_assignment, organization: organization, event: event, user: scanner_user, role: :scanner)
    scanner_headers = auth_headers(scanner_user).merge("X-Organization-Id" => organization.id.to_s)
    post "#{guest_url}/#{other_entry.id}/redeem", headers: scanner_headers
    expect(response).to have_http_status(:forbidden)
  end

  it "exposes sponsor linking state and refuses sponsor and package creation while linking is off" do
    get "/api/v1/organizer/organizations", headers: headers
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.find { |row| row.fetch("id") == organization.id })
      .to include("sponsor_package_linking_enabled" => true)
    get "/api/v1/organizer/sponsors", headers: headers
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to include("linking_enabled" => true)

    allow(Sponsors::PackageManager).to receive(:linking_enabled?).and_return(false)
    get "/api/v1/organizer/organizations", headers: headers
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.find { |row| row.fetch("id") == organization.id })
      .to include("sponsor_package_linking_enabled" => false)
    get "/api/v1/organizer/sponsors", headers: headers
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to include("linking_enabled" => false)

    post "/api/v1/organizer/sponsors", headers: headers, params: { name: "Blocked Sponsor" }
    expect(response).to have_http_status(:unprocessable_entity)
    post packages_url, headers: headers, params: {
      name: "Blocked Package", sponsor_id: sponsor.id, event_id: event.id, claim_deadline_at: deadline.iso8601
    }
    expect(response).to have_http_status(:unprocessable_entity)
  end

  it "excludes roster-reserved holds from sponsor linking and marks linked holds non-deletable" do
    event.update!(max_capacity: 10)
    roster_type = create(:ticket_type, :free, event: event, quantity_available: 4, visibility: :hidden)
    bulk_hold = hold_for(roster_type, name: "Roster bulk", purpose: "sponsor", quantity: 2)
    late_hold = hold_for(roster_type, name: "Roster late", purpose: "comps", quantity: 1)
    RosterEventConfiguration.create!(
      organization: organization,
      event: event,
      ticket_type: roster_type,
      bulk_inventory_allocation: bulk_hold,
      late_inventory_allocation: late_hold,
      configured_by: user
    )
    package = package_for(event: event)
    sponsor_hold = hold_for(quantity: 2)

    expect(Sponsors::PackageManager.eligible_holds(package).pluck(:id)).to eq([sponsor_hold.id])
    expect(bulk_hold.deletable?).to be(false)
    expect(sponsor_hold.deletable?).to be(true)

    post "#{packages_url}/#{package.id}/lines", headers: headers, params: { allocation_id: bulk_hold.id }
    expect(response).to have_http_status(:unprocessable_entity)

    post "#{packages_url}/#{package.id}/lines", headers: headers, params: { allocation_id: sponsor_hold.id }
    expect(response).to have_http_status(:no_content)
    expect(sponsor_hold.reload.deletable?).to be(false)
  end
end

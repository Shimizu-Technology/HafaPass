# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Roster configuration refuses ticket types with sponsor-linked holds" do
  let(:owner) { create(:user) }
  let(:organization) { create(:organization) }
  let!(:owner_membership) { create(:organization_membership, organization: organization, user: owner, role: :owner, status: :active) }
  let(:event) do
    create(:event, organization: organization, status: :published, max_capacity: 20,
      starts_at: 10.days.from_now, ends_at: 10.days.from_now + 8.hours)
  end
  let(:athlete_type) do
    create(:ticket_type, event: event, price_cents: 0, quantity_available: 12, visibility: :hidden,
      is_pass: false, max_per_buyer: nil)
  end
  let!(:bulk_hold) { InventoryAllocation.create!(ticket_type: athlete_type, name: "Roster bulk", purpose: "comps", quantity: 6) }
  let!(:late_hold) { InventoryAllocation.create!(ticket_type: athlete_type, name: "Roster late", purpose: "comps", quantity: 2) }
  let!(:sponsor_hold) { InventoryAllocation.create!(ticket_type: athlete_type, name: "Sponsor block", purpose: "sponsor", quantity: 2) }
  let(:package) do
    organization.sponsor_packages.create!(name: "Example package", sponsor: organization.sponsors.create!(name: "Example Sponsor"),
      event: event, claim_deadline_at: 1.day.from_now.change(usec: 0))
  end

  def configure!
    RosterImports::ConfigurationManager.configure!(
      organization: organization,
      event: event,
      actor: owner,
      ticket_type_id: athlete_type.id,
      bulk_inventory_allocation_id: bulk_hold.id,
      late_inventory_allocation_id: late_hold.id
    )
  end

  it "refuses a ticket type carrying a sponsor-linked hold that has no assignments" do
    allow(Sponsors::PackageManager).to receive(:linking_enabled?).and_return(true)
    Sponsors::PackageManager.new(package, actor: owner).link!(sponsor_hold)
    expect(sponsor_hold.reload.sponsor_package_id).to eq(package.id)
    expect(sponsor_hold.guest_list_entries).to be_empty

    expect { configure! }.to raise_error(RosterImports::ConfigurationManager::Error) { |error|
      expect(error.code).to eq("ticket_type_has_sponsor_package")
    }
    expect(RosterEventConfiguration.where(event_id: event.id)).to be_empty
  end

  it "still configures when no hold on the ticket type is sponsor-linked" do
    package

    expect(configure!).to have_attributes(ticket_type_id: athlete_type.id, bulk_inventory_allocation_id: bulk_hold.id,
      late_inventory_allocation_id: late_hold.id)
  end
end

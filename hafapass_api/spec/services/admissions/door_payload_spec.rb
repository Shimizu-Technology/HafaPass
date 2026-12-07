# frozen_string_literal: true

require "rails_helper"

RSpec.describe Admissions::DoorPayload do
  let(:profile) { create(:organizer_profile) }
  let(:event) { create(:event, :published, organizer_profile: profile) }
  let(:ticket_type) { create(:ticket_type, event: event) }
  let(:order) { create(:order, event: event) }
  let(:ticket) { create(:ticket, event: event, order: order, ticket_type: ticket_type) }

  def build_sponsor_package
    sponsor = Sponsor.create!(organization: profile.organization, name: "Acme Corp")
    package = SponsorPackage.create!(
      organization: profile.organization,
      sponsor: sponsor,
      event: event,
      name: "Gold Package",
      state: :open,
      claim_deadline_at: 1.week.from_now
    )
    allocation = InventoryAllocation.create!(
      ticket_type: ticket_type,
      name: "Sponsor Comps",
      purpose: "sponsor",
      quantity: 10,
      sponsor_package: package
    )
    SponsorPackageLine.create!(
      sponsor_package: package,
      event: event,
      ticket_type: ticket_type,
      inventory_allocation: allocation
    )
    allocation
  end

  describe "sponsor_comp_label" do
    it "is absent for a ticket not linked to a sponsor allocation" do
      payload = described_class.call(ticket, event: event)
      expect(payload).not_to have_key(:sponsor_comp_label)
    end

    it "is present for a direct ticket linked to a sponsor allocation" do
      allocation = build_sponsor_package
      ticket.update!(inventory_allocation: allocation)

      payload = described_class.call(ticket, event: event)
      expect(payload[:sponsor_comp_label]).to eq("Sponsor comp · Acme Corp")
    end

    it "is present for a pass child whose parent ticket holds the allocation" do
      allocation = build_sponsor_package
      pass_type = create(:ticket_type, event: event, is_pass: true, quantity_available: 10)
      pass_order = create(:order, event: event)
      parent = create(:ticket, event: event, order: pass_order, ticket_type: pass_type,
        inventory_allocation: allocation)
      child = create(:ticket, event: event, order: pass_order, ticket_type: ticket_type,
        parent_ticket: parent, inventory_allocation: nil)

      payload = described_class.call(child, event: event)
      expect(payload[:sponsor_comp_label]).to eq("Sponsor comp · Acme Corp")
    end

    it "exposes no sponsor contact data (email, phone, contact name)" do
      sponsor = Sponsor.create!(
        organization: profile.organization,
        name: "Visible Corp",
        contact_name: "ZZ_ContactOnly_ZZ",
        contact_email: "zz_contact@sponsor.example.com",
        contact_phone: "+16715550100"
      )
      package = SponsorPackage.create!(
        organization: profile.organization,
        sponsor: sponsor,
        event: event,
        name: "Diamond Package",
        state: :open,
        claim_deadline_at: 1.week.from_now
      )
      allocation = InventoryAllocation.create!(
        ticket_type: ticket_type,
        name: "Diamond Comps",
        purpose: "sponsor",
        quantity: 5,
        sponsor_package: package
      )
      SponsorPackageLine.create!(
        sponsor_package: package,
        event: event,
        ticket_type: ticket_type,
        inventory_allocation: allocation
      )
      ticket.update!(inventory_allocation: allocation)

      payload = described_class.call(ticket, event: event).to_json
      expect(payload).not_to include("zz_contact@sponsor.example.com")
      expect(payload).not_to include("ZZ_ContactOnly_ZZ")
      expect(payload).not_to include("+16715550100")
      expect(payload).to include("Visible Corp")
    end

    it "is absent when the allocation has no sponsor package" do
      allocation = InventoryAllocation.create!(
        ticket_type: ticket_type,
        name: "General Comps",
        purpose: "comps",
        quantity: 5
      )
      ticket.update!(inventory_allocation: allocation)

      payload = described_class.call(ticket, event: event)
      expect(payload).not_to have_key(:sponsor_comp_label)
    end

    it "respects age/type checks alongside the sponsor marker" do
      allocation = build_sponsor_package
      ticket_type.update!(door_check_mode: "verify", door_alert_label: "CHECK ID")
      ticket.update!(inventory_allocation: allocation)

      payload = described_class.call(ticket, event: event)
      expect(payload[:door_check_mode]).to eq("verify")
      expect(payload[:sponsor_comp_label]).to eq("Sponsor comp · Acme Corp")
    end
  end
end

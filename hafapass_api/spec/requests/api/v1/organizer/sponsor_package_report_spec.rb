# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Organizer sponsor package report", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:user) { create(:user, :organizer) }
  let(:profile) { create(:organizer_profile, user: user) }
  let(:event) { create(:event, :published, organizer_profile: profile, max_capacity: 100) }
  let(:type) { create(:ticket_type, :free, event: event, quantity_available: 100) }
  let(:organization) { event.organization }
  let(:sponsor) { organization.sponsors.create!(name: "Gold Sponsor") }
  let(:deadline) { 1.day.from_now.change(usec: 0) }

  before do
    allow(Sponsors::PackageManager).to receive(:linking_enabled?).and_return(true)
  end

  def owner_headers
    auth_headers(user).merge("X-Organization-Id" => organization.id.to_s)
  end

  def package_for(**scope)
    organization.sponsor_packages.create!({ name: "Report test package", sponsor: sponsor,
      claim_deadline_at: deadline }.merge(scope))
  end

  def hold_for(ticket_type = type, quantity: 10)
    allocation = ticket_type.inventory_allocations.build
    InventoryAllocationManager.new(allocation).save!(name: "Sponsor block", purpose: "sponsor", quantity: quantity)
    allocation
  end

  def link_and_open!(package, allocation)
    manager = Sponsors::PackageManager.new(package, actor: user)
    manager.link!(allocation)
    Sponsors::PackageManager.new(package.reload, actor: user).open!
  end

  def issue_comp(package, allocation, name:, email: "#{name.parameterize}@example.test")
    Sponsors::CompIssuer.call(
      package: package.reload, actor: user,
      idempotency_key: SecureRandom.hex(16),
      recipients: [{
        "name" => name, "email" => email,
        "lines" => [{ "allocation_id" => allocation.id, "quantity" => 1 }]
      }]
    )
  end

  def report_url(package)
    "/api/v1/organizer/sponsor_packages/#{package.id}/report"
  end

  describe "GET /report" do
    it "returns reconciliation counters for a package with assignments and comps" do
      package = package_for(event: event)
      hold = hold_for(type, quantity: 6)
      link_and_open!(package, hold)

      hold.guest_list_entries.create!(
        guest_name: "Guest A", guest_email: "a@example.test", quantity: 2,
        event: event, ticket_type: type
      )
      hold.guest_list_entries.create!(
        guest_name: "Guest B", guest_email: "b@example.test", quantity: 2,
        event: event, ticket_type: type
      )

      issue_comp(package, hold, name: "Comp A")
      issue_comp(package, hold, name: "Comp B")

      get report_url(package), headers: owner_headers
      expect(response).to have_http_status(:ok)

      body = response.parsed_body
      line = body["lines"].first

      expect(line["held"]).to eq(6)
      expect(line["assigned"]).to eq(4)
      expect(line["gross_issued"]).to eq(2)
      expect(line["corrections"]).to eq(0)
      expect(line["returned"]).to eq(0)
      expect(line["net_issued"]).to eq(2)
      expect(line["released"]).to eq(0)

      totals = body["totals"]
      expect(totals["held"]).to eq(6)
      expect(totals["gross_issued"]).to eq(2)
    end

    it "shows deadline release releases ONLY unassigned stock (0 released when fully assigned)" do
      package = package_for(event: event)
      hold = hold_for(type, quantity: 4)
      link_and_open!(package, hold)

      4.times do |i|
        hold.guest_list_entries.create!(
          guest_name: "Guest #{i}", guest_email: "g#{i}@example.test", quantity: 1,
          event: event, ticket_type: type
        )
      end

      travel_to deadline + 1.hour do
        ReleaseInventoryAllocationsJob.perform_now
        hold.reload

        expect(hold.released_quantity).to eq(0)

        get report_url(package), headers: owner_headers
        line = response.parsed_body["lines"].first
        expect(line["released"]).to eq(0)
      end
    end

    it "shows partial release when partially assigned" do
      package = package_for(event: event)
      hold = hold_for(type, quantity: 4)
      link_and_open!(package, hold)

      hold.guest_list_entries.create!(
        guest_name: "Solo Guest", guest_email: "solo@example.test", quantity: 1,
        event: event, ticket_type: type
      )

      travel_to deadline + 1.hour do
        ReleaseInventoryAllocationsJob.perform_now
        hold.reload

        get report_url(package), headers: owner_headers
        line = response.parsed_body["lines"].first
        expect(line["released"]).to eq(3)
        expect(line["held"]).to eq(4)
      end
    end

    it "reconciles same-slot correction without incrementing returned, and prevents face value double-count" do
      package = package_for(event: event)
      hold = hold_for(type, quantity: 4)
      link_and_open!(package, hold)

      results = 4.times.map { |i| issue_comp(package, hold, name: "Comp #{i}") }
      hold.reload

      original_ticket = results[0].orders.first.tickets.where(parent_ticket_id: nil).first
      expect(original_ticket.status).to eq("issued")
      expect(original_ticket.inventory_allocation_id).to eq(hold.id)

      post "/api/v1/organizer/sponsor_packages/#{package.id}/comps/#{original_ticket.id}/correct",
        headers: owner_headers.merge("Idempotency-Key" => "correction-1"),
        params: { name: "Replacement", email: "replacement@example.test" }, as: :json
      expect(response).to have_http_status(:created)
      hold.reload

      get report_url(package), headers: owner_headers
      line = response.parsed_body["lines"].first

      expect(line["gross_issued"]).to eq(5)
      expect(line["corrections"]).to eq(1)
      expect(line["returned"]).to eq(0)
      expect(line["net_issued"]).to eq(4)

      active_root_count = Ticket.where(inventory_allocation_id: hold.id, parent_ticket_id: nil)
        .where.not(status: :cancelled).count
      expect(active_root_count).to eq(4)
      expect(line["face_value_cents"]).to eq(
        Ticket.where(inventory_allocation_id: hold.id, parent_ticket_id: nil)
          .where.not(status: :cancelled).sum(:face_value_cents)
      )

      post "/api/v1/organizer/sponsor_packages/#{package.id}/comps/#{original_ticket.id}/correct",
        headers: owner_headers.merge("Idempotency-Key" => "correction-1"),
        params: { name: "Replacement", email: "replacement@example.test" }, as: :json
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["replayed"]).to eq(true)

      get report_url(package), headers: owner_headers
      line_after = response.parsed_body["lines"].first
      expect(line_after["corrections"]).to eq(1)
      expect(line_after["returned"]).to eq(0)
    end

    it "reconciles committed public claims" do
      package = package_for(event: event)
      hold = hold_for(type, quantity: 10)
      link_and_open!(package, hold)
      allow(Sponsors::ClaimService).to receive(:policy_enabled?).and_return(true)

      claim_link = Sponsors::ClaimLinkManager.create!(package.reload, actor: user)

      claim = SponsorClaim.create!(
        sponsor_package: package, sponsor_claim_link: claim_link,
        claim_key_digest: SecureRandom.hex(32), request_digest: SecureRandom.hex(32),
        status: :completed, recipient_count: 1
      )
      order = Order.create!(
        event: event, buyer_name: "Claimer",
        buyer_email: "claimer@example.test", status: :completed, source: "sponsor_claim",
        sponsor_claim: claim, sponsor_claim_recipient_ordinal: 1
      )
      Ticket.create!(
        order: order, event: event, ticket_type: type,
        inventory_allocation: hold, status: :issued, face_value_cents: 5000
      )
      hold.update_column(:issued_quantity, hold.issued_quantity + 1)

      get report_url(package), headers: owner_headers
      line = response.parsed_body["lines"].first

      expect(line["claimed"]).to eq(1)
      expect(line["gross_issued"]).to eq(1)
      expect(line["net_issued"]).to eq(1)
      expect(line["unclaimed"]).to be >= 0
    end

    it "counts pass parents once for stock and children per night for admissions" do
      night1 = create(:event, :published, organizer_profile: profile, max_capacity: 100, title: "Night 1")
      night2 = create(:event, :published, organizer_profile: profile, max_capacity: 100, title: "Night 2")
      pass_type = create(:ticket_type, :free, event: event, quantity_available: 100, is_pass: true)
      pass_type.ticket_type_included_events.create!(included_event: night1, position: 0)
      pass_type.ticket_type_included_events.create!(included_event: night2, position: 1)

      package = package_for(event: event)
      hold = hold_for(pass_type, quantity: 4)
      link_and_open!(package, hold)

      result = issue_comp(package, hold, name: "Pass Holder")
      parent = result.orders.first.tickets.where(parent_ticket_id: nil).first
      children = parent.child_tickets.reload

      expect(children.length).to be >= 2

      child_night1 = children.find { |c| c.event_id == night1.id }
      if child_night1
        create(:admission_action,
          organization: organization, event: night1, ticket: child_night1,
          kind: :admit, result: :accepted, reason_code: "admitted")
        create(:admission_action,
          organization: organization, event: night1, ticket: child_night1,
          kind: :admit, result: :accepted, reason_code: "re_entry",
          action_uuid: "re-entry-#{SecureRandom.hex(4)}")
      end

      get report_url(package), headers: owner_headers
      line = response.parsed_body["lines"].first

      expect(line["gross_issued"]).to eq(1)
      expect(line["net_issued"]).to eq(1)

      nights = line["nights"]
      if child_night1
        night1_data = nights.find { |n| n["event_id"] == night1.id }
        night2_data = nights.find { |n| n["event_id"] == night2.id }
        expect(night1_data["checked_in"]).to eq(1)
        expect(night1_data["no_show"]).to eq(0)
        expect(night2_data["checked_in"]).to eq(0)
        expect(night2_data["no_show"]).to eq(1)
      end
    end

    it "excludes reversed admissions from checked_in" do
      package = package_for(event: event)
      hold = hold_for(type, quantity: 4)
      link_and_open!(package, hold)

      result = issue_comp(package, hold, name: "Reversed Guest")
      ticket = result.orders.first.tickets.where(parent_ticket_id: nil).first

      admit = create(:admission_action,
        organization: organization, event: event, ticket: ticket,
        kind: :admit, result: :accepted, reason_code: "admitted")
      create(:admission_action,
        organization: organization, event: event, ticket: ticket,
        kind: :reverse, result: :accepted, reason_code: "reversed",
        reverses_action: admit,
        action_uuid: "reverse-#{SecureRandom.hex(4)}")

      get report_url(package), headers: owner_headers
      line = response.parsed_body["lines"].first
      nights = line["nights"]
      night_data = nights.find { |n| n["event_id"] == event.id }

      expect(night_data["checked_in"]).to eq(0)
      expect(night_data["no_show"]).to eq(1)
    end

    it "shows face value separately from $0 charges" do
      package = package_for(event: event)
      hold = hold_for(type, quantity: 4)
      link_and_open!(package, hold)

      result = issue_comp(package, hold, name: "FV Guest")
      ticket = result.orders.first.tickets.where(parent_ticket_id: nil).first
      ticket.update_column(:face_value_cents, 7500)

      get report_url(package), headers: owner_headers
      line = response.parsed_body["lines"].first

      expect(line["face_value_cents"]).to eq(7500)

      order = result.orders.first
      expect(order.total_cents).to eq(0)
    end

    it "keeps report accessible with sponsor_public_claims OFF" do
      package = package_for(event: event)
      hold = hold_for(type, quantity: 4)
      link_and_open!(package, hold)
      allow(Sponsors::ClaimService).to receive(:policy_enabled?).and_return(false)

      get report_url(package), headers: owner_headers
      expect(response).to have_http_status(:ok)

      body = response.parsed_body
      expect(body["lines"]).to be_an(Array)
      expect(body["totals"]).to be_a(Hash)
    end

    it "enforces recipient-detail permission on raw JSON" do
      package = package_for(event: event)
      hold = hold_for(type, quantity: 4)
      link_and_open!(package, hold)
      issue_comp(package, hold, name: "Secret Guest")

      get report_url(package), headers: owner_headers
      body = response.parsed_body
      expect(body["can_view_recipients"]).to eq(true)
      expect(body["lines"].first).to have_key("recipients")
      expect(body["lines"].first["recipients"].first["name"]).to eq("Secret Guest")

      inventory_only_user = create(:user)
      create(:organization_membership, organization: organization, user: inventory_only_user, role: :manager)

      allow(OrganizationAuthorization).to receive(:allowed?).and_call_original
      allow(OrganizationAuthorization).to receive(:allowed?).with(
        hash_including(permission: :view_attendees)
      ).and_return(false)

      get report_url(package), headers: auth_headers(inventory_only_user).merge("X-Organization-Id" => organization.id.to_s)
      body2 = response.parsed_body
      expect(body2["can_view_recipients"]).to eq(false)
      expect(body2["lines"].first).not_to have_key("recipients")
    end
  end
end

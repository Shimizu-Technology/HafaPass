# frozen_string_literal: true

require "rails_helper"
require "timeout"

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

      hold.guest_list_entries.create!(guest_name: "Guest A", guest_email: "a@example.test", quantity: 2, event: event, ticket_type: type)
      hold.guest_list_entries.create!(guest_name: "Guest B", guest_email: "b@example.test", quantity: 2, event: event, ticket_type: type)

      issue_comp(package, hold, name: "Comp A")
      issue_comp(package, hold, name: "Comp B")

      get report_url(package), headers: owner_headers
      expect(response).to have_http_status(:ok)
      expect(response.headers["Cache-Control"]).to include("private")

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

      4.times { |i| hold.guest_list_entries.create!(guest_name: "Guest #{i}", guest_email: "g#{i}@example.test", quantity: 1, event: event, ticket_type: type) }

      travel_to deadline + 1.hour do
        ReleaseInventoryAllocationsJob.perform_now
        hold.reload
        expect(hold.released_quantity).to eq(0)

        get report_url(package), headers: owner_headers
        expect(response.parsed_body["lines"].first["released"]).to eq(0)
      end
    end

    it "shows partial release when partially assigned, then late named redemption reconciles" do
      package = package_for(event: event)
      hold = hold_for(type, quantity: 4)
      link_and_open!(package, hold)

      entry = hold.guest_list_entries.create!(guest_name: "Solo Guest", guest_email: "solo@example.test", quantity: 1, event: event, ticket_type: type)

      travel_to deadline + 1.hour do
        ReleaseInventoryAllocationsJob.perform_now
        hold.reload

        get report_url(package), headers: owner_headers
        line = response.parsed_body["lines"].first
        expect(line["released"]).to eq(3)
        expect(line["held"]).to eq(4)

        post "/api/v1/organizer/events/#{event.id}/guest_list/#{entry.id}/redeem",
          headers: owner_headers, as: :json
        expect(response).to have_http_status(:ok)
        hold.reload

        get report_url(package), headers: owner_headers
        line2 = response.parsed_body["lines"].first
        expect(line2["held"]).to eq(4)
        expect(line2["assigned"]).to eq(1)
        expect(line2["gross_issued"]).to eq(1)
        expect(line2["net_issued"]).to eq(1)
        expect(line2["released"]).to eq(3)
        expect(line2["unclaimed"]).to eq(0)
      end
    end

    it "reconciles same-slot correction without incrementing returned, and prevents face value double-count" do
      package = package_for(event: event)
      hold = hold_for(type, quantity: 4)
      link_and_open!(package, hold)

      results = 4.times.map { |i| issue_comp(package, hold, name: "Comp #{i}") }
      hold.reload
      original_ticket = results[0].orders.first.tickets.where(parent_ticket_id: nil).first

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
      expect(line["face_value_cents"]).to eq(
        Ticket.where(inventory_allocation_id: hold.id, parent_ticket_id: nil)
          .where(status: %w[issued checked_in]).sum(:face_value_cents)
      )

      post "/api/v1/organizer/sponsor_packages/#{package.id}/comps/#{original_ticket.id}/correct",
        headers: owner_headers.merge("Idempotency-Key" => "correction-1"),
        params: { name: "Replacement", email: "replacement@example.test" }, as: :json
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["replayed"]).to eq(true)

      get report_url(package), headers: owner_headers
      expect(response.parsed_body["lines"].first["corrections"]).to eq(1)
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
        event: event, buyer_name: "Claimer", buyer_email: "claimer@example.test",
        status: :completed, source: "sponsor_claim",
        sponsor_claim: claim, sponsor_claim_recipient_ordinal: 1
      )
      Ticket.create!(order: order, event: event, ticket_type: type, inventory_allocation: hold, status: :issued, face_value_cents: 5000)
      hold.update_column(:issued_quantity, hold.issued_quantity + 1)

      get report_url(package), headers: owner_headers
      line = response.parsed_body["lines"].first
      expect(line["claimed"]).to eq(1)
      expect(line["gross_issued"]).to eq(1)
      expect(line["net_issued"]).to eq(1)
    end

    it "ignores rejected tombstone and processing SponsorClaim rows" do
      package = package_for(event: event)
      hold = hold_for(type, quantity: 10)
      link_and_open!(package, hold)
      allow(Sponsors::ClaimService).to receive(:policy_enabled?).and_return(true)

      claim_link = Sponsors::ClaimLinkManager.create!(package.reload, actor: user)
      # Rejected tombstone created by lookup recovery or post-rollback fencing (0 orders)
      SponsorClaim.create!(
        sponsor_package: package, sponsor_claim_link: claim_link,
        claim_key_digest: SecureRandom.hex(32), request_digest: SecureRandom.hex(32),
        status: :rejected, recipient_count: 0
      )
      # Processing claim (in-flight or stale lease)
      processing_claim = SponsorClaim.create!(
        sponsor_package: package, sponsor_claim_link: claim_link,
        claim_key_digest: SecureRandom.hex(32), request_digest: SecureRandom.hex(32),
        status: :processing, recipient_count: 0
      )
      # Even if an uncommitted/orphaned order were attached to a non-completed claim, ignore it
      processing_order = Order.create!(
        event: event, buyer_name: "In Flight", buyer_email: "inflight@example.test",
        status: :pending, source: "sponsor_claim",
        sponsor_claim: processing_claim, sponsor_claim_recipient_ordinal: 1
      )
      Ticket.create!(order: processing_order, event: event, ticket_type: type, inventory_allocation: hold, status: :issued, face_value_cents: 5000)

      get report_url(package), headers: owner_headers
      expect(response).to have_http_status(:ok)
      line = response.parsed_body["lines"].first
      expect(line["claimed"]).to eq(0)
      expect(line["gross_issued"]).to eq(0)
      expect(line["net_issued"]).to eq(0)
      expect(line["unclaimed"]).to eq(10)
      expect(line["face_value_cents"]).to eq(0)
      expect(line["recipients"]).to eq([])
      expect(line["nights"]).to eq([])
    end

    it "reconciles a corrected multi-night family pass with an archived included night and cancelled numbered slot" do
      night_a = create(:event, :published, organizer_profile: profile, max_capacity: 10, title: "Archived Night",
        starts_at: 2.days.ago, ends_at: 2.days.ago + 3.hours)
      night_b = create(:event, :published, organizer_profile: profile, max_capacity: 10, title: "Upcoming Night",
        starts_at: 2.days.from_now, ends_at: 2.days.from_now + 3.hours)
      pass_type = create(:ticket_type, :free, event: event, quantity_available: 10, is_pass: true, admissions_per_night: 2)
      pass_type.ticket_type_included_events.create!(included_event: night_a, position: 0)
      pass_type.ticket_type_included_events.create!(included_event: night_b, position: 1)

      package = package_for(event: event)
      hold = hold_for(pass_type, quantity: 2)
      link_and_open!(package, hold)

      issued = issue_comp(package, hold, name: "Original Family")
      root = issued.orders.first.tickets.where(parent_ticket_id: nil).sole
      root.update_column(:face_value_cents, 12_000)
      root.child_tickets.find_by!(event_id: night_a.id, pass_admission_number: 1)
        .update!(status: :cancelled, cancelled_at: 1.hour.ago, cancellation_reason: "guest_cancelled")

      EventLifecycle.call(event: night_a, action: :complete, actor: user)
      Settlements::Finalizer.call(event: night_a.reload, actor: user)
      EventLifecycle.call(event: night_a.reload, action: :archive, actor: user)

      post "/api/v1/organizer/sponsor_packages/#{package.id}/comps/#{root.id}/correct",
        headers: owner_headers.merge("Idempotency-Key" => "archived-family-report-correct"),
        params: { name: "Replacement Family", email: "repfam@example.test" }, as: :json
      expect(response).to have_http_status(:created)

      get report_url(package), headers: owner_headers
      expect(response).to have_http_status(:ok)
      line = response.parsed_body["lines"].first

      expect(line["gross_issued"]).to eq(2)
      expect(line["corrections"]).to eq(1)
      expect(line["returned"]).to eq(0)
      expect(line["net_issued"]).to eq(1)
      expect(line["recipients"].map { |r| r["name"] }).to eq(["Replacement Family"])

      night_a_data = line["nights"].find { |n| n["event_id"] == night_a.id }
      night_b_data = line["nights"].find { |n| n["event_id"] == night_b.id }
      expect(night_a_data["scannable_count"]).to eq(1)
      expect(night_b_data["scannable_count"]).to eq(2)
    end

    it "never counts a pass parent as scannable when all included nights are cancelled" do
      night1 = create(:event, :published, organizer_profile: profile, max_capacity: 100, title: "Cancelled Night")
      pass_type = create(:ticket_type, :free, event: event, quantity_available: 100, is_pass: true)
      pass_type.ticket_type_included_events.create!(included_event: night1, position: 0)

      package = package_for(event: event)
      hold = hold_for(pass_type, quantity: 2)
      link_and_open!(package, hold)

      issued = issue_comp(package, hold, name: "All Cancelled Pass")
      parent = issued.orders.first.tickets.where(parent_ticket_id: nil).sole
      parent.child_tickets.update_all(status: :cancelled, cancelled_at: Time.current, cancellation_reason: "event_cancelled")

      get report_url(package), headers: owner_headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["lines"].first["nights"]).to eq([])
    end

    it "counts a subsequent real cancellation of a corrected replacement as returned without counting the corrected slot" do
      package = package_for(event: event)
      hold = hold_for(type, quantity: 2)
      link_and_open!(package, hold)

      issued = issue_comp(package, hold, name: "Original Guest")
      original_ticket = issued.orders.first.tickets.where(parent_ticket_id: nil).sole

      post "/api/v1/organizer/sponsor_packages/#{package.id}/comps/#{original_ticket.id}/correct",
        headers: owner_headers.merge("Idempotency-Key" => "correct-then-return"),
        params: { name: "Replacement Guest", email: "rep@example.test" }, as: :json
      expect(response).to have_http_status(:created)

      replacement_ticket = SponsorCompCorrection.find_by!(old_ticket_id: original_ticket.id).replacement_ticket
      replacement_ticket.update!(status: :cancelled, cancelled_at: Time.current, cancellation_reason: "buyer_cancelled")

      get report_url(package), headers: owner_headers
      line = response.parsed_body["lines"].first
      expect(line["gross_issued"]).to eq(2)
      expect(line["corrections"]).to eq(1)
      expect(line["returned"]).to eq(1)
      expect(line["net_issued"]).to eq(0)
      expect(line["recipients"]).to eq([])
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

      child_night1 = children.find { |c| c.event_id == night1.id }
      expect(child_night1).to be_present

      create(:admission_action, organization: organization, event: night1, ticket: child_night1, kind: :admit, result: :accepted, reason_code: "admitted")
      create(:admission_action, organization: organization, event: night1, ticket: child_night1, kind: :admit, result: :accepted, reason_code: "re_entry", action_uuid: "re-entry-#{SecureRandom.hex(4)}")

      get report_url(package), headers: owner_headers
      line = response.parsed_body["lines"].first

      expect(line["gross_issued"]).to eq(1)
      expect(line["net_issued"]).to eq(1)

      nights = line["nights"]
      night1_data = nights.find { |n| n["event_id"] == night1.id }
      night2_data = nights.find { |n| n["event_id"] == night2.id }
      expect(night1_data["checked_in"]).to eq(1)
      expect(night1_data["no_show"]).to eq(0)
      expect(night2_data["checked_in"]).to eq(0)
      expect(night2_data["no_show"]).to eq(1)
    end

    it "excludes reversed admissions from checked_in" do
      package = package_for(event: event)
      hold = hold_for(type, quantity: 4)
      link_and_open!(package, hold)

      result = issue_comp(package, hold, name: "Reversed Guest")
      ticket = result.orders.first.tickets.where(parent_ticket_id: nil).first

      admit = create(:admission_action, organization: organization, event: event, ticket: ticket, kind: :admit, result: :accepted, reason_code: "admitted")
      create(:admission_action, organization: organization, event: event, ticket: ticket, kind: :reverse, result: :accepted, reason_code: "reversed", reverses_action: admit, action_uuid: "reverse-#{SecureRandom.hex(4)}")

      get report_url(package), headers: owner_headers
      night_data = response.parsed_body["lines"].first["nights"].find { |n| n["event_id"] == event.id }
      expect(night_data["checked_in"]).to eq(0)
      expect(night_data["no_show"]).to eq(1)
    end

    it "does not let cooldown re_entered keep an undone admission checked in, while counting a subsequent fresh admit" do
      package = package_for(event: event)
      hold = hold_for(type, quantity: 4)
      link_and_open!(package, hold)

      result = issue_comp(package, hold, name: "Re-entry Guest")
      ticket = result.orders.first.tickets.where(parent_ticket_id: nil).sole

      # 1. Primary admit + cooldown re-entry -> checked_in: 1, no_show: 0
      admit = create(:admission_action, organization: organization, event: event, ticket: ticket,
        kind: :admit, result: :accepted, reason_code: "admitted", action_uuid: "admit-1-#{SecureRandom.hex(4)}")
      create(:admission_action, organization: organization, event: event, ticket: ticket,
        kind: :admit, result: :accepted, reason_code: "re_entered", action_uuid: "reenter-#{SecureRandom.hex(4)}")
      ticket.update_column(:status, Ticket.statuses[:checked_in])

      get report_url(package), headers: owner_headers
      night_after_reentry = response.parsed_body["lines"].sole["nights"].find { |n| n["event_id"] == event.id }
      expect(night_after_reentry["checked_in"]).to eq(1)
      expect(night_after_reentry["no_show"]).to eq(0)

      # 2. Authorized undo / reversal of original admit -> checked_in: 0, no_show: 1 (re_entered does not keep it checked in)
      create(:admission_action, organization: organization, event: event, ticket: ticket,
        kind: :reverse, result: :accepted, reason_code: "admission_reversed",
        reverses_action: admit, action_uuid: "undo-#{SecureRandom.hex(4)}")
      ticket.update_column(:status, Ticket.statuses[:issued])

      get report_url(package), headers: owner_headers
      night_after_undo = response.parsed_body["lines"].sole["nights"].find { |n| n["event_id"] == event.id }
      expect(night_after_undo["checked_in"]).to eq(0)
      expect(night_after_undo["no_show"]).to eq(1)

      # 3. Subsequent fresh primary admit -> checked_in: 1, no_show: 0
      create(:admission_action, organization: organization, event: event, ticket: ticket,
        kind: :admit, result: :accepted, reason_code: "admitted", action_uuid: "admit-2-#{SecureRandom.hex(4)}")
      ticket.update_column(:status, Ticket.statuses[:checked_in])

      get report_url(package), headers: owner_headers
      night_after_fresh_admit = response.parsed_body["lines"].sole["nights"].find { |n| n["event_id"] == event.id }
      expect(night_after_fresh_admit["checked_in"]).to eq(1)
      expect(night_after_fresh_admit["no_show"]).to eq(0)
    end

    it "flags legacy pre-link hold activity as unreconciled and excludes pre-link recipients while preserving normal holds" do
      # Legacy hold with a pre-link generic comp created BEFORE linking to the sponsor package
      legacy_hold = hold_for(type, quantity: 6)
      pre_link_time = 2.hours.ago
      pre_link_order = Order.create!(
        event: event, buyer_name: "Unrelated Pre-Link Guest", buyer_email: "prelink@example.test",
        status: :completed, source: "guest_list", created_at: pre_link_time, updated_at: pre_link_time
      )
      Ticket.create!(
        order: pre_link_order, event: event, ticket_type: type, inventory_allocation: legacy_hold,
        attendee_name: "Unrelated Pre-Link Guest", attendee_email: "prelink@example.test",
        status: :issued, face_value_cents: 5000, created_at: pre_link_time, updated_at: pre_link_time
      )
      legacy_hold.update_column(:issued_quantity, 1)

      legacy_package = package_for(event: event, name: "Legacy Linked Package")
      # Simulate pre-p1.21 link by inserting SponsorPackageLine directly (bypassing new eligible_holds guard)
      SponsorPackageLine.create!(
        sponsor_package: legacy_package, event: event, ticket_type: type, inventory_allocation: legacy_hold
      )
      legacy_hold.update_column(:sponsor_package_id, legacy_package.id)
      legacy_package.update_column(:state, SponsorPackage.states[:open])

      # Post-link sponsor comp issued after linking SHOULD appear in recipients
      issue_comp(legacy_package, legacy_hold, name: "Legitimate Sponsor Guest", email: "sponsor-guest@example.test")

      get report_url(legacy_package), headers: owner_headers
      expect(response).to have_http_status(:ok)
      legacy_body = response.parsed_body
      expect(legacy_body["has_unreconciled_lines"]).to eq(true)
      legacy_line = legacy_body["lines"].sole
      expect(legacy_line["unreconciled_pre_link_activity"]).to eq(true)
      expect(legacy_line["can_view_recipients"]).to eq(true)
      expect(legacy_line["recipients"].map { |r| r["name"] }).to eq(["Legitimate Sponsor Guest"])
      expect(response.body).not_to include("Unrelated Pre-Link Guest", "prelink@example.test")

      # Sponsor rollup also flags has_unreconciled_lines: true and never leaks pre-link recipient PII
      get "/api/v1/organizer/sponsors/#{sponsor.id}/report", headers: owner_headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["has_unreconciled_lines"]).to eq(true)
      expect(response.body).not_to include("Unrelated Pre-Link Guest", "prelink@example.test")

      # Normal hold linked before first issuance has unreconciled_pre_link_activity: false & normal reporting
      clean_sponsor = organization.sponsors.create!(name: "Clean Sponsor")
      clean_type = create(:ticket_type, :free, event: event, quantity_available: 100, name: "Clean Type")
      clean_package = organization.sponsor_packages.create!(
        name: "Clean Package", sponsor: clean_sponsor, event: event, claim_deadline_at: deadline
      )
      clean_hold = hold_for(clean_type, quantity: 4)
      link_and_open!(clean_package, clean_hold)
      issue_comp(clean_package, clean_hold, name: "Clean Guest", email: "clean@example.test")

      get report_url(clean_package), headers: owner_headers
      expect(response).to have_http_status(:ok)
      clean_body = response.parsed_body
      expect(clean_body["has_unreconciled_lines"]).to eq(false)
      clean_line = clean_body["lines"].sole
      expect(clean_line["unreconciled_pre_link_activity"]).to eq(false)
      expect(clean_line["gross_issued"]).to eq(1)
      expect(clean_line["recipients"].map { |r| r["name"] }).to eq(["Clean Guest"])

      get "/api/v1/organizer/sponsors/#{clean_sponsor.id}/report", headers: owner_headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["has_unreconciled_lines"]).to eq(false)
    end

    it "omits recipients from pre-link guest assignments redeemed after linking while keeping post-link guest assignments and totals intact" do
      legacy_hold = hold_for(type, quantity: 6)
      pre_link_time = 2.hours.ago
      pre_link_entry = legacy_hold.guest_list_entries.create!(
        event: event, ticket_type: type,
        guest_name: "Legacy Pre-Link Assignee", guest_email: "legacy-assignee@example.test",
        quantity: 1, created_at: pre_link_time, updated_at: pre_link_time
      )

      legacy_package = package_for(event: event, name: "Legacy Guest Assignment Package")
      SponsorPackageLine.create!(
        sponsor_package: legacy_package, event: event, ticket_type: type, inventory_allocation: legacy_hold
      )
      legacy_hold.update_column(:sponsor_package_id, legacy_package.id)
      legacy_package.update_column(:state, SponsorPackage.states[:open])

      # Redeem the pre-link guest assignment AFTER linking (post-link ticket tied to pre-link guest_list_entry)
      post "/api/v1/organizer/events/#{event.id}/guest_list/#{pre_link_entry.id}/redeem",
        headers: owner_headers, as: :json
      expect(response).to have_http_status(:ok)

      # Assign and redeem a post-link guest assignment on the same linked hold
      post_link_entry = Sponsors::PackageManager.new(legacy_package.reload, actor: user).assign!(
        legacy_hold.reload,
        guest_name: "Post-Link Sponsor Assignee", guest_email: "post-link-assignee@example.test", quantity: 1
      )
      post "/api/v1/organizer/events/#{event.id}/guest_list/#{post_link_entry.id}/redeem",
        headers: owner_headers, as: :json
      expect(response).to have_http_status(:ok)

      get report_url(legacy_package), headers: owner_headers
      expect(response).to have_http_status(:ok)

      body = response.parsed_body
      expect(body["has_unreconciled_lines"]).to eq(true)
      line = body["lines"].sole
      expect(line["unreconciled_pre_link_activity"]).to eq(true)
      expect(line["can_view_recipients"]).to eq(true)
      expect(line["held"]).to eq(6)
      expect(line["assigned"]).to eq(2)
      expect(line["gross_issued"]).to eq(2)
      expect(line["net_issued"]).to eq(2)
      expect(line["unclaimed"]).to eq(4)
      expect(line["recipients"].map { |r| [r["name"], r["email"], r["source"]] }).to eq([
        ["Post-Link Sponsor Assignee", "post-link-assignee@example.test", "named_comp"]
      ])
      expect(response.body).not_to include("Legacy Pre-Link Assignee", "legacy-assignee@example.test")
    end

    it "counts lead-override admissions as checked in" do
      package = package_for(event: event)
      hold = hold_for(type, quantity: 4)
      link_and_open!(package, hold)

      result = issue_comp(package, hold, name: "Override Guest")
      ticket = result.orders.first.tickets.where(parent_ticket_id: nil).first

      create(:admission_action, organization: organization, event: event, ticket: ticket, kind: :override, result: :accepted, reason_code: "lead_override_admitted")

      get report_url(package), headers: owner_headers
      night_data = response.parsed_body["lines"].first["nights"].find { |n| n["event_id"] == event.id }
      expect(night_data["checked_in"]).to eq(1)
      expect(night_data["no_show"]).to eq(0)
    end

    it "excludes transferred tickets from active counts, face value and no-show" do
      package = package_for(event: event)
      hold = hold_for(type, quantity: 4)
      link_and_open!(package, hold)

      result = issue_comp(package, hold, name: "Will Transfer")
      ticket = result.orders.first.tickets.where(parent_ticket_id: nil).first
      ticket.update_column(:face_value_cents, 5000)
      ticket.update_columns(status: :transferred)

      get report_url(package), headers: owner_headers
      line = response.parsed_body["lines"].first
      expect(line["face_value_cents"]).to eq(0)
      nights = line["nights"]
      expect(nights).to be_empty
    end

    it "shows face value separately from $0 charges" do
      package = package_for(event: event)
      hold = hold_for(type, quantity: 4)
      link_and_open!(package, hold)

      result = issue_comp(package, hold, name: "FV Guest")
      ticket = result.orders.first.tickets.where(parent_ticket_id: nil).first
      ticket.update_column(:face_value_cents, 7500)

      get report_url(package), headers: owner_headers
      expect(response.parsed_body["lines"].first["face_value_cents"]).to eq(7500)
      expect(result.orders.first.total_cents).to eq(0)
    end

    it "keeps report accessible with sponsor_public_claims OFF" do
      package = package_for(event: event)
      hold = hold_for(type, quantity: 4)
      link_and_open!(package, hold)
      allow(Sponsors::ClaimService).to receive(:policy_enabled?).and_return(false)

      get report_url(package), headers: owner_headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["lines"]).to be_an(Array)
    end

    it "enforces event-scoped manage_inventory on the package's selling events" do
      package = package_for(event: event)
      hold = hold_for(type, quantity: 4)
      link_and_open!(package, hold)

      restricted_user = create(:user)
      create(:organization_membership, organization: organization, user: restricted_user, role: :manager)
      allow(OrganizationAuthorization).to receive(:permissions_for_events).and_call_original
      allow(OrganizationAuthorization).to receive(:permissions_for_events)
        .with(hash_including(user: restricted_user, organization: organization))
        .and_return(event.id => { manage_inventory: false, view_attendees: false })

      get report_url(package), headers: auth_headers(restricted_user).merge("X-Organization-Id" => organization.id.to_s)
      expect(response).to have_http_status(:forbidden)
    end

    it "gates recipients per line in a multi-event series package" do
      series = create(:event_series, organization: organization)
      event2 = create(:event, :published, organizer_profile: profile, max_capacity: 100)
      series.event_series_memberships.create!(event: event, role: :regular_night, position: 0)
      series.event_series_memberships.create!(event: event2, role: :regular_night, position: 1)

      type2 = create(:ticket_type, :free, event: event2, quantity_available: 100)
      package = package_for(event_series: series)
      hold1 = hold_for(type, quantity: 4)
      hold2 = hold_for(type2, quantity: 4)
      link_and_open!(package, hold1)
      Sponsors::PackageManager.new(package.reload, actor: user).link!(hold2)

      issue_comp(package, hold1, name: "Guest Event1")
      issue_comp(package, hold2, name: "Guest Event2")

      partial_user = create(:user)
      create(:organization_membership, organization: organization, user: partial_user, role: :manager)

      allow(OrganizationAuthorization).to receive(:permissions_for_events)
        .with(hash_including(user: partial_user, organization: organization))
        .and_return(
          event.id => { manage_inventory: true, view_attendees: true },
          event2.id => { manage_inventory: true, view_attendees: false }
        )

      expect(Sponsors::PackageReport).to receive(:batch_recipients).with([hold1.id]).and_call_original

      get report_url(package), headers: auth_headers(partial_user).merge("X-Organization-Id" => organization.id.to_s)
      expect(response).to have_http_status(:ok)
      body = response.parsed_body

      line1 = body["lines"].find { |l| l["event_id"] == event.id }
      line2 = body["lines"].find { |l| l["event_id"] == event2.id }

      expect(line1["can_view_recipients"]).to eq(true)
      expect(line1).to have_key("recipients")
      expect(line2["can_view_recipients"]).to eq(false)
      expect(line2).not_to have_key("recipients")
      expect(body["can_view_recipients"]).to eq(false)
    end

    it "enforces recipient-detail permission on raw JSON and skips loading PII when disallowed" do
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
      allow(OrganizationAuthorization).to receive(:permissions_for_events)
        .with(hash_including(user: inventory_only_user, organization: organization))
        .and_return(event.id => { manage_inventory: true, view_attendees: false })

      expect(Sponsors::PackageReport).not_to receive(:batch_recipients)

      get report_url(package), headers: auth_headers(inventory_only_user).merge("X-Organization-Id" => organization.id.to_s)
      body2 = response.parsed_body
      expect(body2["can_view_recipients"]).to eq(false)
      expect(body2["lines"].first).not_to have_key("recipients")
    end

    it "projects only non-PII columns for issued pass child tickets in aggregate-only reports" do
      night1 = create(:event, :published, organizer_profile: profile, max_capacity: 100, title: "Pass Night 1",
        starts_at: 2.days.from_now)
      night2 = create(:event, :published, organizer_profile: profile, max_capacity: 100, title: "Pass Night 2",
        starts_at: 3.days.from_now)
      pass_type = create(:ticket_type, :free, event: event, quantity_available: 100, is_pass: true)
      pass_type.ticket_type_included_events.create!(included_event: night1, position: 0)
      pass_type.ticket_type_included_events.create!(included_event: night2, position: 1)

      package = package_for(event: event)
      hold = hold_for(pass_type, quantity: 4)
      link_and_open!(package, hold)

      issued = issue_comp(package, hold, name: "Pass Secret Guest", email: "pass-secret@example.test")
      root = issued.orders.sole.tickets.where(parent_ticket_id: nil).sole
      child1 = root.child_tickets.find_by!(event_id: night1.id)
      child2 = root.child_tickets.find_by!(event_id: night2.id)
      root.child_tickets.update_all(
        attendee_name: "Pass Secret Guest",
        attendee_email: "pass-secret@example.test",
        holder_email: "pass-holder-secret@example.test"
      )
      expect(child1.reload.attendee_name).to eq("Pass Secret Guest")
      expect(child1.attendee_email).to eq("pass-secret@example.test")
      expect(child1.holder_email).to eq("pass-holder-secret@example.test")

      # Admit Night 1 only; leave Night 2 as no-show
      create(:admission_action, organization: organization, event: night1, ticket: child1,
        kind: :admit, result: :accepted, reason_code: "admitted")

      capture_sql = lambda do |&block|
        queries = []
        callback = lambda do |_name, _start, _finish, _id, payload|
          next if payload[:name] == "SCHEMA" || payload[:cached]
          next if payload[:sql].match?(/\A\s*(BEGIN|COMMIT|ROLLBACK|SAVEPOINT|RELEASE SAVEPOINT|SET TRANSACTION)/i)

          queries << payload[:sql]
        end
        ActiveSupport::Notifications.subscribed(callback, "sql.active_record", &block)
        queries
      end

      assert_no_ticket_pii_sql = lambda do |queries|
        child_queries = queries.select { |sql| sql.include?('"tickets"') && sql.include?('"parent_ticket_id"') }
        expect(child_queries).not_to be_empty
        queries.each do |sql|
          expect(sql).not_to match(/["']?tickets["']?\.\*/i)
          expect(sql).not_to match(/\battendee_name\b|\battendee_email\b|\bholder_email\b/i)
        end
      end

      # 1. Sponsor summary (include_recipients: false)
      summary_queries = capture_sql.call do
        get "/api/v1/organizer/sponsors/#{sponsor.id}/report", headers: owner_headers
        expect(response).to have_http_status(:ok)
      end
      assert_no_ticket_pii_sql.call(summary_queries)

      summary_body = response.parsed_body
      expect(response.body).not_to include("Pass Secret Guest", "pass-secret@example.test", "pass-holder-secret@example.test")
      expect(summary_body["packages"].sole["lines"].sole).not_to have_key("recipients")
      summary_nights = summary_body["totals"]["nights"]
      expect(summary_nights.map { |n| [n["event_id"], n["scannable_count"], n["checked_in"], n["no_show"]] }).to eq([
        [night1.id, 1, 1, 0],
        [night2.id, 1, 0, 1]
      ])

      # 2. Package report without view_attendees
      inventory_only_user = create(:user)
      create(:organization_membership, organization: organization, user: inventory_only_user, role: :manager)
      allow(OrganizationAuthorization).to receive(:permissions_for_events)
        .with(hash_including(user: inventory_only_user, organization: organization))
        .and_return(event.id => { manage_inventory: true, view_attendees: false })

      package_queries = capture_sql.call do
        get report_url(package), headers: auth_headers(inventory_only_user).merge("X-Organization-Id" => organization.id.to_s)
        expect(response).to have_http_status(:ok)
      end
      assert_no_ticket_pii_sql.call(package_queries)

      pkg_body = response.parsed_body
      expect(response.body).not_to include("Pass Secret Guest", "pass-secret@example.test", "pass-holder-secret@example.test")
      expect(pkg_body["can_view_recipients"]).to eq(false)
      expect(pkg_body["lines"].sole).not_to have_key("recipients")
      expect(pkg_body["totals"]["nights"].map { |n| [n["event_id"], n["scannable_count"], n["checked_in"], n["no_show"]] }).to eq([
        [night1.id, 1, 1, 0],
        [night2.id, 1, 0, 1]
      ])
      expect(child2.reload).to be_issued
    end

    it "agrees with InventoryAllocation#report on returned and net_issued across pass child cancellation, correction, and return" do
      night1 = create(:event, :published, organizer_profile: profile, max_capacity: 100, title: "Pass Night 1")
      night2 = create(:event, :published, organizer_profile: profile, max_capacity: 100, title: "Pass Night 2")
      pass_type = create(:ticket_type, :free, event: event, quantity_available: 100, is_pass: true)
      pass_type.ticket_type_included_events.create!(included_event: night1, position: 0)
      pass_type.ticket_type_included_events.create!(included_event: night2, position: 1)

      package = package_for(event: event)
      hold = hold_for(pass_type, quantity: 4)
      link_and_open!(package, hold)

      issued = issue_comp(package, hold, name: "Pass Guest")
      root = issued.orders.sole.tickets.where(parent_ticket_id: nil).sole
      child = root.child_tickets.find_by!(event_id: night1.id)

      # Cancel a single child night (defensively even if child carried inventory_allocation_id)
      child.update_columns(status: :cancelled, cancelled_at: Time.current, cancellation_reason: "guest_cancelled",
        inventory_allocation_id: hold.id)

      get report_url(package), headers: owner_headers
      line = response.parsed_body["lines"].sole
      hold_report = hold.reload.report
      expect(line["returned"]).to eq(0)
      expect(line["net_issued"]).to eq(1)
      expect(hold_report[:returned_quantity]).to eq(line["returned"])
      expect(hold_report[:net_issued_quantity]).to eq(line["net_issued"])

      # Same-slot correction must keep returned = 0 and net_issued = 1 in both reports
      post "/api/v1/organizer/sponsor_packages/#{package.id}/comps/#{root.id}/correct",
        headers: owner_headers.merge("Idempotency-Key" => "agree-correction"),
        params: { name: "Corrected Pass Guest", email: "corrected-pass@example.test" }, as: :json
      expect(response).to have_http_status(:created)

      get report_url(package), headers: owner_headers
      line2 = response.parsed_body["lines"].sole
      hold_report2 = hold.reload.report
      expect(line2["returned"]).to eq(0)
      expect(line2["net_issued"]).to eq(1)
      expect(line2["corrections"]).to eq(1)
      expect(hold_report2[:returned_quantity]).to eq(line2["returned"])
      expect(hold_report2[:net_issued_quantity]).to eq(line2["net_issued"])

      # Real cancellation of replacement root increments returned to 1 in both reports
      replacement_root = SponsorCompCorrection.find_by!(old_ticket_id: root.id).replacement_ticket
      replacement_root.update!(status: :cancelled, cancelled_at: Time.current, cancellation_reason: "buyer_cancelled")

      get report_url(package), headers: owner_headers
      line3 = response.parsed_body["lines"].sole
      hold_report3 = hold.reload.report
      expect(line3["returned"]).to eq(1)
      expect(line3["net_issued"]).to eq(0)
      expect(hold_report3[:returned_quantity]).to eq(line3["returned"])
      expect(hold_report3[:net_issued_quantity]).to eq(line3["net_issued"])
    end

    it "prevents unlinking or relinking a hold with reportable history between sponsors" do
      sponsor_b = organization.sponsors.create!(name: "Silver Sponsor")
      type_b = create(:ticket_type, :free, event: event, quantity_available: 100, name: "VIP")

      package_a = package_for(event: event)
      hold_used = hold_for(type, quantity: 4)
      hold_extra = hold_for(type_b, quantity: 4)
      link_and_open!(package_a, hold_used)
      Sponsors::PackageManager.new(package_a.reload, actor: user).link!(hold_extra)

      package_b = organization.sponsor_packages.create!(name: "Sponsor B Package", sponsor: sponsor_b,
        claim_deadline_at: deadline, event: event)

      allow(Sponsors::ClaimService).to receive(:policy_enabled?).and_return(true)
      claim_link = Sponsors::ClaimLinkManager.create!(package_a.reload, actor: user)
      claim = SponsorClaim.create!(
        sponsor_package: package_a, sponsor_claim_link: claim_link,
        claim_key_digest: SecureRandom.hex(32), request_digest: SecureRandom.hex(32),
        status: :completed, recipient_count: 1
      )
      order = Order.create!(
        event: event, buyer_name: "Sponsor A Claimer", buyer_email: "a-claimer@example.test",
        status: :completed, source: "sponsor_claim",
        sponsor_claim: claim, sponsor_claim_recipient_ordinal: 1
      )
      ticket = Ticket.create!(order: order, event: event, ticket_type: type, inventory_allocation: hold_used,
        status: :issued, face_value_cents: 5000)
      hold_used.update_column(:issued_quantity, 1)
      create(:admission_action, organization: organization, event: event, ticket: ticket,
        kind: :admit, result: :accepted, reason_code: "admitted")

      # Snapshot both sponsors' reports before the attempted move
      get "/api/v1/organizer/sponsors/#{sponsor.id}/report", headers: owner_headers
      sponsor_a_before = response.parsed_body
      expect(sponsor_a_before["totals"]["claimed"]).to eq(1)
      expect(sponsor_a_before["totals"]["net_issued"]).to eq(1)
      expect(sponsor_a_before["totals"]["nights"].sole["checked_in"]).to eq(1)

      get "/api/v1/organizer/sponsors/#{sponsor_b.id}/report", headers: owner_headers
      sponsor_b_before = response.parsed_body
      expect(sponsor_b_before["totals"]["held"]).to eq(0)
      expect(sponsor_b_before["totals"]["claimed"]).to eq(0)

      # Attempt to unlink hold_used from Sponsor A (while open package still has hold_extra) -> rejected
      delete "/api/v1/organizer/sponsor_packages/#{package_a.id}/lines/#{hold_used.id}", headers: owner_headers
      expect(response).to have_http_status(:unprocessable_entity)

      # Even an already-unlinked hold with historical activity is excluded from eligible_holds and cannot link to Sponsor B
      orphan_used = hold_for(type, quantity: 2)
      orphan_used.update_column(:issued_quantity, 1)
      expect(Sponsors::PackageManager.eligible_holds(package_b).pluck(:id)).not_to include(orphan_used.id)
      post "/api/v1/organizer/sponsor_packages/#{package_b.id}/lines",
        headers: owner_headers, params: { allocation_id: orphan_used.id }
      expect(response).to have_http_status(:unprocessable_entity)

      # Both sponsors' reports remain 100% accurate and attributed to Sponsor A
      get "/api/v1/organizer/sponsors/#{sponsor.id}/report", headers: owner_headers
      expect(response.parsed_body["totals"]).to eq(sponsor_a_before["totals"])
      expect(response.parsed_body["packages"].sole["lines"].find { |l| l["allocation_id"] == hold_used.id }["claimed"]).to eq(1)

      get "/api/v1/organizer/sponsors/#{sponsor_b.id}/report", headers: owner_headers
      expect(response.parsed_body["totals"]).to eq(sponsor_b_before["totals"])
      expect(response.parsed_body["packages"].sole["lines"]).to eq([])
    end
  end

  describe "GET /sponsors/:id/report (sponsor-level rollup)" do
    it "aggregates across multiple packages for the same sponsor" do
      package1 = package_for(event: event)
      hold1 = hold_for(type, quantity: 4)
      link_and_open!(package1, hold1)
      issue_comp(package1, hold1, name: "Pkg1 Guest")

      event2 = create(:event, :published, organizer_profile: profile, max_capacity: 100)
      type2 = create(:ticket_type, :free, event: event2, quantity_available: 100)
      package2 = organization.sponsor_packages.create!(name: "Package 2", sponsor: sponsor,
        claim_deadline_at: deadline, event: event2)
      hold2 = hold_for(type2, quantity: 6)
      link_and_open!(package2, hold2)
      issue_comp(package2, hold2, name: "Pkg2 Guest")

      get "/api/v1/organizer/sponsors/#{sponsor.id}/report", headers: owner_headers
      expect(response).to have_http_status(:ok)

      body = response.parsed_body
      expect(body["sponsor"]["name"]).to eq("Gold Sponsor")
      expect(body["packages"].length).to eq(2)
      expect(body["totals"]["held"]).to eq(10)
      expect(body["totals"]["gross_issued"]).to eq(2)
      expect(body["total_packages_count"]).to eq(2)
      expect(body["included_packages_count"]).to eq(2)
      expect(body["omitted_packages_count"]).to eq(0)
      expect(body["partial"]).to eq(false)
    end

    it "surfaces partial-scope counts when packages are omitted by event permissions" do
      package1 = package_for(event: event)
      hold1 = hold_for(type, quantity: 4)
      link_and_open!(package1, hold1)
      issue_comp(package1, hold1, name: "Visible Guest")

      event2 = create(:event, :published, organizer_profile: profile, max_capacity: 100)
      type2 = create(:ticket_type, :free, event: event2, quantity_available: 100)
      package2 = organization.sponsor_packages.create!(name: "Hidden Package", sponsor: sponsor,
        claim_deadline_at: deadline, event: event2)
      hold2 = hold_for(type2, quantity: 6)
      link_and_open!(package2, hold2)
      issue_comp(package2, hold2, name: "Hidden Guest")

      partial_user = create(:user)
      create(:organization_membership, organization: organization, user: partial_user, role: :manager)
      allow(OrganizationAuthorization).to receive(:permissions_for_events)
        .with(hash_including(user: partial_user, organization: organization))
        .and_return(
          event.id => { manage_inventory: true, view_attendees: true },
          event2.id => { manage_inventory: false, view_attendees: false }
        )

      get "/api/v1/organizer/sponsors/#{sponsor.id}/report",
        headers: auth_headers(partial_user).merge("X-Organization-Id" => organization.id.to_s)
      expect(response).to have_http_status(:ok)

      body = response.parsed_body
      expect(body["packages"].length).to eq(1)
      expect(body["totals"]["held"]).to eq(4)
      expect(body["total_packages_count"]).to eq(2)
      expect(body["included_packages_count"]).to eq(1)
      expect(body["omitted_packages_count"]).to eq(1)
      expect(body["partial"]).to eq(true)
    end

    it "batches queries in O(1) across multiple packages and skips recipient PII loads" do
      event2 = create(:event, :published, organizer_profile: profile, max_capacity: 100)
      series = create(:event_series, organization: organization)
      series.event_series_memberships.create!(event: event, role: :regular_night, position: 0)
      series.event_series_memberships.create!(event: event2, role: :regular_night, position: 1)

      count_sql_queries = lambda do |&block|
        queries = []
        callback = lambda do |_name, _start, _finish, _id, payload|
          next if payload[:name] == "SCHEMA" || payload[:cached]
          next if payload[:sql].match?(/\A\s*(BEGIN|COMMIT|ROLLBACK|SAVEPOINT|RELEASE SAVEPOINT|SET TRANSACTION)/i)

          queries << payload[:sql]
        end
        ActiveSupport::Notifications.subscribed(callback, "sql.active_record", &block)
        queries.size
      end

      # Build 1 package first to measure baseline query count
      pkg1 = package_for(event: event)
      h1 = hold_for(type, quantity: 4)
      link_and_open!(pkg1, h1)
      issue_comp(pkg1, h1, name: "Budget Guest 1")

      expect(Sponsors::PackageReport).not_to receive(:batch_recipients)
      baseline_queries = count_sql_queries.call do
        get "/api/v1/organizer/sponsors/#{sponsor.id}/report", headers: owner_headers
        expect(response).to have_http_status(:ok)
      end

      # Add 3 more packages (including series packages sharing repeated selling events)
      3.times do |idx|
        tt_a = create(:ticket_type, :free, event: event, quantity_available: 100, name: "Tier A #{idx}")
        tt_b = create(:ticket_type, :free, event: event2, quantity_available: 100, name: "Tier B #{idx}")
        pkg = if idx.even?
          organization.sponsor_packages.create!(name: "Extra Event Pkg #{idx}", sponsor: sponsor,
            claim_deadline_at: deadline, event: event)
        else
          organization.sponsor_packages.create!(name: "Extra Series Pkg #{idx}", sponsor: sponsor,
            claim_deadline_at: deadline, event_series: series)
        end
        ha = hold_for(tt_a, quantity: 4)
        link_and_open!(pkg, ha)
        issue_comp(pkg, ha, name: "Extra Guest A #{idx}")
        if idx.odd?
          hb = hold_for(tt_b, quantity: 4)
          Sponsors::PackageManager.new(pkg.reload, actor: user).link!(hb)
          issue_comp(pkg, hb, name: "Extra Guest B #{idx}")
        end
      end

      multi_package_queries = count_sql_queries.call do
        get "/api/v1/organizer/sponsors/#{sponsor.id}/report", headers: owner_headers
        expect(response).to have_http_status(:ok)
      end

      expect(response.parsed_body["packages"].length).to eq(4)
      # Adding 3 more packages + series memberships adds at most 1 query (EventSeriesMembership lookup) — strictly O(1)
      expect(multi_package_queries).to be <= baseline_queries + 2
      expect(multi_package_queries).to be <= 25
    end
  end
end

RSpec.describe "Sponsor package report MVCC snapshot consistency", :non_transactional, type: :request do
  self.use_transactional_tests = false

  let(:user) { create(:user, :organizer) }
  let(:profile) { create(:organizer_profile, user: user) }
  let(:event) { create(:event, :published, organizer_profile: profile, max_capacity: 100) }
  let(:type) { create(:ticket_type, :free, event: event, quantity_available: 100) }
  let(:organization) { event.organization }
  let(:sponsor) { organization.sponsors.create!(name: "Snapshot Sponsor") }
  let(:deadline) { 1.day.from_now.change(usec: 0) }

  def owner_headers
    auth_headers(user).merge("X-Organization-Id" => organization.id.to_s)
  end

  before do
    allow(Sponsors::PackageManager).to receive(:linking_enabled?).and_return(true)
    allow(LaunchCapabilities).to receive(:enabled?).and_call_original
    allow(LaunchCapabilities).to receive(:enabled?).with(:sponsor_public_claims, anything).and_return(true)
  end

  def setup_claimable_package!(name: "Snapshot Pkg", ticket_type: type, hold_name: "Snapshot Hold", quantity: 10)
    package = organization.sponsor_packages.create!(
      name: name, sponsor: sponsor, event: ticket_type.event, claim_deadline_at: deadline
    )
    hold = ticket_type.inventory_allocations.build
    InventoryAllocationManager.new(hold).save!(name: hold_name, purpose: "sponsor", quantity: quantity)
    mgr = Sponsors::PackageManager.new(package, actor: user)
    mgr.link!(hold)
    Sponsors::PackageManager.new(package.reload, actor: user).open!
    claim_link = Sponsors::ClaimLinkManager.create!(package.reload, actor: user)
    [package.reload, hold.reload, claim_link.raw_token]
  end

  it "returns a single consistent snapshot when a public claim commits between allocation preload and ticket reads" do
    package, hold, raw_token = setup_claimable_package!
    claim_committed = false

    allow_any_instance_of(Sponsors::PackageReport).to receive(:load_root_tickets).and_wrap_original do |original, *args|
      unless claim_committed
        claim_committed = true
        worker = Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do
            Sponsors::ClaimService.claim(
              raw_token: raw_token,
              idempotency_key: "snapshot-race-single",
              recipients: [{ name: "Race Claimer", email: "race@example.test",
                lines: [{ allocation_id: hold.id, quantity: 1 }] }],
              lines: []
            )
          end
        end
        Timeout.timeout(10) { worker.value }
      end
      original.call(*args)
    end

    # First read captured its REPEATABLE READ snapshot BEFORE the concurrent claim committed
    before_result = Sponsors::PackageReport.call(
      package,
      permitted_recipient_event_ids: [event.id],
      include_recipients: true
    )
    line_before = before_result[:lines].sole
    expect(line_before[:claimed]).to eq(0)
    expect(line_before[:gross_issued]).to eq(0)
    expect(line_before[:net_issued]).to eq(0)
    expect(line_before[:unclaimed]).to eq(10)
    expect(line_before[:recipients]).to eq([])
    expect(line_before[:nights]).to eq([])

    # Confirm the claim actually committed during the read, and a subsequent snapshot sees post-claim state
    expect(SponsorClaim.where(status: :completed).count).to eq(1)
    expect(hold.reload.issued_quantity).to eq(1)

    after_result = Sponsors::PackageReport.call(
      package,
      permitted_recipient_event_ids: [event.id],
      include_recipients: true
    )
    line_after = after_result[:lines].sole
    expect(line_after[:claimed]).to eq(1)
    expect(line_after[:gross_issued]).to eq(1)
    expect(line_after[:net_issued]).to eq(1)
    expect(line_after[:unclaimed]).to eq(9)
    expect(line_after[:recipients].map { |r| r[:name] }).to eq(["Race Claimer"])
  end

  it "keeps batched multi-package sponsor rollups snapshot-consistent under concurrent claim commits" do
    type_b = create(:ticket_type, :free, event: event, quantity_available: 100, name: "Snapshot Type B")
    package_a, hold_a, raw_token_a = setup_claimable_package!(
      name: "Snapshot Pkg A", ticket_type: type, hold_name: "Snapshot Hold A", quantity: 10
    )
    package_b, hold_b, raw_token_b = setup_claimable_package!(
      name: "Snapshot Pkg B", ticket_type: type_b, hold_name: "Snapshot Hold B", quantity: 6
    )
    claim_committed = false

    allow_any_instance_of(Sponsors::PackageReport).to receive(:load_root_tickets).and_wrap_original do |original, *args|
      unless claim_committed
        claim_committed = true
        worker = Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do
            Sponsors::ClaimService.claim(
              raw_token: raw_token_a,
              idempotency_key: "snapshot-race-rollup-a",
              recipients: [{ name: "Rollup Claimer A", email: "rollup-a@example.test",
                lines: [{ allocation_id: hold_a.id, quantity: 1 }] }],
              lines: []
            )
            Sponsors::ClaimService.claim(
              raw_token: raw_token_b,
              idempotency_key: "snapshot-race-rollup-b",
              recipients: [{ name: "Rollup Claimer B", email: "rollup-b@example.test",
                lines: [{ allocation_id: hold_b.id, quantity: 1 }] }],
              lines: []
            )
          end
        end
        Timeout.timeout(10) { worker.value }
      end
      original.call(*args)
    end

    rollup_before = Sponsors::PackageReport.for_sponsor([package_a, package_b], include_recipients: false)
    pkg_a_before = rollup_before[:packages].find { |p| p[:package]["id"] == package_a.id }[:lines].sole
    pkg_b_before = rollup_before[:packages].find { |p| p[:package]["id"] == package_b.id }[:lines].sole

    expect(pkg_a_before[:claimed]).to eq(0)
    expect(pkg_a_before[:gross_issued]).to eq(0)
    expect(pkg_a_before[:net_issued]).to eq(0)
    expect(pkg_a_before[:unclaimed]).to eq(10)
    expect(pkg_b_before[:claimed]).to eq(0)
    expect(pkg_b_before[:gross_issued]).to eq(0)
    expect(pkg_b_before[:net_issued]).to eq(0)
    expect(pkg_b_before[:unclaimed]).to eq(6)
    expect(rollup_before[:totals][:held]).to eq(16)
    expect(rollup_before[:totals][:claimed]).to eq(0)
    expect(rollup_before[:totals][:gross_issued]).to eq(0)
    expect(rollup_before[:totals][:net_issued]).to eq(0)
    expect(rollup_before[:totals][:unclaimed]).to eq(16)

    expect(SponsorClaim.where(status: :completed).count).to eq(2)
    expect(hold_a.reload.issued_quantity).to eq(1)
    expect(hold_b.reload.issued_quantity).to eq(1)

    rollup_after = Sponsors::PackageReport.for_sponsor([package_a, package_b], include_recipients: false)
    pkg_a_after = rollup_after[:packages].find { |p| p[:package]["id"] == package_a.id }[:lines].sole
    pkg_b_after = rollup_after[:packages].find { |p| p[:package]["id"] == package_b.id }[:lines].sole

    expect(pkg_a_after[:claimed]).to eq(1)
    expect(pkg_a_after[:gross_issued]).to eq(1)
    expect(pkg_a_after[:net_issued]).to eq(1)
    expect(pkg_a_after[:unclaimed]).to eq(9)
    expect(pkg_b_after[:claimed]).to eq(1)
    expect(pkg_b_after[:gross_issued]).to eq(1)
    expect(pkg_b_after[:net_issued]).to eq(1)
    expect(pkg_b_after[:unclaimed]).to eq(5)
    expect(rollup_after[:totals][:held]).to eq(16)
    expect(rollup_after[:totals][:claimed]).to eq(2)
    expect(rollup_after[:totals][:gross_issued]).to eq(2)
    expect(rollup_after[:totals][:net_issued]).to eq(2)
    expect(rollup_after[:totals][:unclaimed]).to eq(14)
  end

  it "never returns state: draft alongside gross_issued: 1 when a draft package opens and issues a comp after controller lookup" do
    # 1. Single-package report: draft package opened + comp issued AFTER set_package lookup, BEFORE PackageReport snapshot
    package = organization.sponsor_packages.create!(
      name: "Draft Race Package", sponsor: sponsor, event: event, claim_deadline_at: deadline
    )
    hold = type.inventory_allocations.build
    InventoryAllocationManager.new(hold).save!(name: "Draft Race Hold", purpose: "sponsor", quantity: 4)
    Sponsors::PackageManager.new(package, actor: user).link!(hold)
    expect(package.reload.state).to eq("draft")

    opened_and_issued = false
    allow(Sponsors::PackageReport).to receive(:call).and_wrap_original do |original, *args, **kwargs|
      unless opened_and_issued
        opened_and_issued = true
        worker = Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do
            pkg = SponsorPackage.find(package.id)
            Sponsors::PackageManager.new(pkg, actor: user).open!
            Sponsors::CompIssuer.call(
              package: pkg.reload, actor: user,
              idempotency_key: "draft-race-single-comp",
              recipients: [{
                "name" => "Post Open Comp", "email" => "post-open@example.test",
                "lines" => [{ "allocation_id" => hold.id, "quantity" => 1 }]
              }]
            )
          end
        end
        Timeout.timeout(10) { worker.value }
      end
      original.call(*args, **kwargs)
    end

    get "/api/v1/organizer/sponsor_packages/#{package.id}/report", headers: owner_headers
    expect(response).to have_http_status(:ok)
    single_body = response.parsed_body
    expect(single_body["package"]["state"]).to eq("open")
    expect(single_body["lines"].sole["gross_issued"]).to eq(1)

    # 2. Sponsor rollup: draft package opened + comp issued DURING the REPEATABLE READ snapshot
    type2 = create(:ticket_type, :free, event: event, quantity_available: 100, name: "Draft Race Type 2")
    rollup_sponsor = organization.sponsors.create!(name: "Draft Rollup Sponsor")
    draft_pkg = organization.sponsor_packages.create!(
      name: "Draft Rollup Package", sponsor: rollup_sponsor, event: event, claim_deadline_at: deadline
    )
    hold2 = type2.inventory_allocations.build
    InventoryAllocationManager.new(hold2).save!(name: "Draft Rollup Hold", purpose: "sponsor", quantity: 4)
    Sponsors::PackageManager.new(draft_pkg, actor: user).link!(hold2)
    stale_draft_pkg = draft_pkg.reload
    expect(stale_draft_pkg.state).to eq("draft")

    rollup_mutated = false
    allow_any_instance_of(Sponsors::PackageReport).to receive(:load_root_tickets).and_wrap_original do |original, *args|
      unless rollup_mutated
        rollup_mutated = true
        worker = Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do
            pkg = SponsorPackage.find(draft_pkg.id)
            Sponsors::PackageManager.new(pkg, actor: user).open!
            Sponsors::CompIssuer.call(
              package: pkg.reload, actor: user,
              idempotency_key: "draft-race-rollup-comp",
              recipients: [{
                "name" => "Rollup Post Open Comp", "email" => "rollup-post-open@example.test",
                "lines" => [{ "allocation_id" => hold2.id, "quantity" => 1 }]
              }]
            )
          end
        end
        Timeout.timeout(10) { worker.value }
      end
      original.call(*args)
    end

    # Snapshot started BEFORE the concurrent open+comp -> must see BOTH draft AND gross_issued: 0
    get "/api/v1/organizer/sponsors/#{rollup_sponsor.id}/report", headers: owner_headers
    expect(response).to have_http_status(:ok)
    rollup_before_body = response.parsed_body
    expect(rollup_before_body["packages"].sole["package"]["state"]).to eq("draft")
    expect(rollup_before_body["packages"].sole["lines"].sole["gross_issued"]).to eq(0)
    expect(rollup_before_body["total_packages_count"]).to eq(1)
    expect(rollup_before_body["included_packages_count"]).to eq(1)
    expect(rollup_before_body["omitted_packages_count"]).to eq(0)
    expect(rollup_before_body["partial"]).to eq(false)

    # Subsequent rollup request sees BOTH open AND gross_issued: 1
    get "/api/v1/organizer/sponsors/#{rollup_sponsor.id}/report", headers: owner_headers
    expect(response).to have_http_status(:ok)
    rollup_after_body = response.parsed_body
    expect(rollup_after_body["packages"].sole["package"]["state"]).to eq("open")
    expect(rollup_after_body["packages"].sole["lines"].sole["gross_issued"]).to eq(1)
    expect(rollup_after_body["total_packages_count"]).to eq(1)
    expect(rollup_after_body["included_packages_count"]).to eq(1)
    expect(rollup_after_body["omitted_packages_count"]).to eq(0)
    expect(rollup_after_body["partial"]).to eq(false)

    # Passing a stale in-memory draft record to for_sponsor also reloads inside the snapshot
    reloaded_rollup = Sponsors::PackageReport.for_sponsor([stale_draft_pkg], include_recipients: false)
    expect(reloaded_rollup[:packages].sole[:package]["state"]).to eq("open")
    expect(reloaded_rollup[:packages].sole[:lines].sole[:gross_issued]).to eq(1)
  end

  it "authorizes single-package report inside the snapshot when permissions are revoked before the snapshot starts" do
    package, hold, _raw_token = setup_claimable_package!(
      name: "Auth Race Package", ticket_type: type, hold_name: "Auth Race Hold", quantity: 4
    )
    Sponsors::CompIssuer.call(
      package: package, actor: user,
      idempotency_key: "auth-race-comp-1",
      recipients: [{
        "name" => "Confidential Sponsor Guest", "email" => "confidential@example.test",
        "lines" => [{ "allocation_id" => hold.id, "quantity" => 1 }]
      }]
    )

    # 1. Revoking view_attendees right before the report snapshot starts omits recipient PII without calling batch_recipients
    attendee_revoked_user = create(:user)
    create(:organization_membership, organization: organization, user: attendee_revoked_user, role: :manager)
    assignment = organization.event_staff_assignments.create!(
      event: event, user: attendee_revoked_user, role: :box_office, status: :active
    )

    allow(OrganizationAuthorization).to receive(:permissions_for_events).and_call_original
    allow(OrganizationAuthorization).to receive(:permissions_for_events)
      .with(hash_including(user: attendee_revoked_user, organization: organization)) do |events:, **|
        expect(ActiveRecord::Base.connection.open_transactions).to be > 0
        can_view = organization.event_staff_assignments.where(user: attendee_revoked_user, event_id: event.id).effective.exists?
        events.index_by(&:id).transform_values { { manage_inventory: true, view_attendees: can_view } }
      end

    view_revoked = false
    allow(Sponsors::PackageReport).to receive(:call).and_wrap_original do |original, *args, **kwargs|
      unless view_revoked
        view_revoked = true
        worker = Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do
            EventStaffAssignment.find(assignment.id).update!(status: :revoked)
          end
        end
        Timeout.timeout(10) { worker.value }
      end
      original.call(*args, **kwargs)
    end

    expect(Sponsors::PackageReport).not_to receive(:batch_recipients)
    get "/api/v1/organizer/sponsor_packages/#{package.id}/report",
      headers: auth_headers(attendee_revoked_user).merge("X-Organization-Id" => organization.id.to_s)
    expect(response).to have_http_status(:ok)
    body = response.parsed_body
    expect(body["can_view_recipients"]).to eq(false)
    expect(body["lines"].sole["can_view_recipients"]).to eq(false)
    expect(body["lines"].sole).not_to have_key("recipients")
    expect(response.body).not_to include("Confidential Sponsor Guest", "confidential@example.test")

    # 2. Revoking manage_inventory (membership revoked) right before the report snapshot starts returns 403 Forbidden
    revoked_manager = create(:user)
    membership = create(:organization_membership, organization: organization, user: revoked_manager, role: :manager)

    inventory_revoked = false
    allow(Sponsors::PackageReport).to receive(:call).and_wrap_original do |original, *args, **kwargs|
      unless inventory_revoked
        inventory_revoked = true
        worker = Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do
            OrganizationMembership.find(membership.id).update!(status: :revoked)
          end
        end
        Timeout.timeout(10) { worker.value }
      end
      original.call(*args, **kwargs)
    end

    get "/api/v1/organizer/sponsor_packages/#{package.id}/report",
      headers: auth_headers(revoked_manager).merge("X-Organization-Id" => organization.id.to_s)
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body["error"]).to eq("You do not have permission to perform this action")
    expect(response.body).not_to include("Confidential Sponsor Guest", "confidential@example.test")
  end

  it "keeps rollup package list and scope counts snapshot-consistent when a new package and scope change commit mid-snapshot" do
    rollup_sponsor = organization.sponsors.create!(name: "Scope Race Sponsor")
    event2 = create(:event, :published, organizer_profile: profile, max_capacity: 100)
    series = create(:event_series, organization: organization)
    series.event_series_memberships.create!(event: event, role: :regular_night, position: 0)

    pkg_visible = organization.sponsor_packages.create!(
      name: "Visible Package", sponsor: rollup_sponsor, event: event, claim_deadline_at: deadline
    )
    pkg_series = organization.sponsor_packages.create!(
      name: "Series Package", sponsor: rollup_sponsor, event_series: series, claim_deadline_at: deadline
    )

    partial_user = create(:user)
    create(:organization_membership, organization: organization, user: partial_user, role: :manager)
    partial_headers = auth_headers(partial_user).merge("X-Organization-Id" => organization.id.to_s)

    allow(OrganizationAuthorization).to receive(:permissions_for_events).and_call_original
    allow(OrganizationAuthorization).to receive(:permissions_for_events)
      .with(hash_including(user: partial_user, organization: organization))
      .and_return(
        event.id => { manage_inventory: true, view_attendees: true },
        event2.id => { manage_inventory: false, view_attendees: false }
      )

    new_pkg = nil
    mutated = false
    allow(Sponsors::PackageReport).to receive(:load_sponsor_packages).and_wrap_original do |original, *args|
      unless mutated
        mutated = true
        expect(ActiveRecord::Base.connection.open_transactions).to be > 0
        worker = Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do
            new_pkg = organization.sponsor_packages.create!(
              name: "Concurrent New Package", sponsor: rollup_sponsor, event: event, claim_deadline_at: deadline
            )
            series.event_series_memberships.create!(event: event2, role: :regular_night, position: 1)
          end
        end
        Timeout.timeout(10) { worker.value }
      end
      original.call(*args)
    end

    # In-flight request pinned its snapshot at sponsor lookup BEFORE the concurrent package & series scope commits
    get "/api/v1/organizer/sponsors/#{rollup_sponsor.id}/report", headers: partial_headers
    expect(response).to have_http_status(:ok)
    before_body = response.parsed_body
    expect(before_body["packages"].map { |p| p["package"]["id"] }).to eq([pkg_series.id, pkg_visible.id])
    expect(before_body["total_packages_count"]).to eq(2)
    expect(before_body["included_packages_count"]).to eq(2)
    expect(before_body["omitted_packages_count"]).to eq(0)
    expect(before_body["partial"]).to eq(false)

    expect(new_pkg).to be_present

    # Fresh subsequent request sees both the new package AND the series scope change omitting pkg_series
    get "/api/v1/organizer/sponsors/#{rollup_sponsor.id}/report", headers: partial_headers
    expect(response).to have_http_status(:ok)
    after_body = response.parsed_body
    expect(after_body["packages"].map { |p| p["package"]["id"] }).to eq([new_pkg.id, pkg_visible.id])
    expect(after_body["total_packages_count"]).to eq(3)
    expect(after_body["included_packages_count"]).to eq(2)
    expect(after_body["omitted_packages_count"]).to eq(1)
    expect(after_body["partial"]).to eq(true)
  end
end

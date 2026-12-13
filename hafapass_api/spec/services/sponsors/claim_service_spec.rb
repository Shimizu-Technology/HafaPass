# frozen_string_literal: true

require "rails_helper"

RSpec.describe Sponsors::ClaimService do
  include ActiveSupport::Testing::TimeHelpers

  let(:event) { create(:event, :published, max_capacity: 50) }
  let(:organization) { event.organization }
  let(:type) { create(:ticket_type, event: event, name: "GA", price_cents: 5000, quantity_available: 20) }
  let(:sponsor) { organization.sponsors.create!(name: "Acme Corp") }
  let(:actor) { create(:user) }
  let(:package) do
    organization.sponsor_packages.create!(name: "Acme Pkg", sponsor: sponsor, event: event,
      claim_deadline_at: 3.days.from_now.change(usec: 0))
  end

  before do
    create(:organization_membership, organization: organization, user: actor, role: :manager)
    allow(Sponsors::PackageManager).to receive(:linking_enabled?).and_return(true)
    allow(LaunchCapabilities).to receive(:enabled?).and_call_original
    allow(LaunchCapabilities).to receive(:enabled?).with(:sponsor_public_claims, anything).and_return(true)
  end

  def manager
    Sponsors::PackageManager.new(SponsorPackage.find(package.id), actor: actor)
  end

  def hold_for(ticket_type = type, quantity: 10)
    hold = ticket_type.inventory_allocations.build
    InventoryAllocationManager.new(hold).save!(name: "Sponsor block", quantity: quantity, purpose: "sponsor")
    hold
  end

  def link_and_open!(*holds)
    holds.each { |hold| manager.link!(hold) }
    manager.open!
  end

  def create_claim_link!
    Sponsors::ClaimLinkManager.create!(SponsorPackage.find(package.id), actor: actor)
  end

  def lookup(token)
    described_class.lookup(token)
  end

  def claim(token, key: "claim-key-1", recipients:, age_acknowledgement: nil)
    described_class.claim(raw_token: token, idempotency_key: key, recipients: recipients,
      lines: [], age_acknowledgement: age_acknowledgement)
  end

  def recipient(name, email, *lines)
    { name: name, email: email, lines: lines.map { |hold, qty| { allocation_id: hold.id, quantity: qty } } }
  end

  describe ".lookup" do
    it "returns available lines, deadline and caps for a valid token" do
      hold = hold_for
      link_and_open!(hold)
      link = create_claim_link!

      result = lookup(link.raw_token)

      expect(result.package[:name]).to eq("Acme Pkg")
      expect(result.lines.size).to eq(1)
      expect(result.lines.first[:allocation_id]).to eq(hold.id)
      expect(result.lines.first[:ticket_type_id]).to eq(type.id)
      expect(result.lines.first[:event_starts_at]).to eq(event.starts_at&.iso8601)
      expect(result.lines.first[:event_timezone]).to eq(event.timezone.presence || "Pacific/Guam")
      expect(result.lines.first[:quantity_available]).to eq(10)
      expect(result.deadline).to eq(package.claim_deadline_at.iso8601)
    end

    it "rejects an expired link" do
      hold = hold_for
      link_and_open!(hold)
      link = create_claim_link!
      link.update_columns(expires_at: 1.hour.ago)

      expect { lookup(link.raw_token) }.to raise_error(Sponsors::PackageManager::Invalid, /expired/)
    end

    it "rejects a revoked link" do
      hold = hold_for
      link_and_open!(hold)
      link = create_claim_link!
      link.revoke!

      expect { lookup(link.raw_token) }.to raise_error(Sponsors::PackageManager::Invalid, /revoked/)
    end

    it "rejects an invalid token" do
      expect { lookup("not-a-real-token") }.to raise_error(Sponsors::PackageManager::Invalid, /not valid/)
    end

    it "rejects when policy is off" do
      hold = hold_for
      link_and_open!(hold)
      link = create_claim_link!
      allow(LaunchCapabilities).to receive(:enabled?).with(:sponsor_public_claims, anything).and_return(false)

      expect { lookup(link.raw_token) }.to raise_error(Sponsors::PackageManager::Invalid, /not available/)
    end

    it "excludes deactivated required waivers while keeping active published required waivers with ticket_type_ids visible" do
      vip_type = create(:ticket_type, event: event, name: "VIP", price_cents: 9000, quantity_available: 10)
      active_waiver = create(:event_waiver, event: event, title: "Active Waiver", required: true, active: true)
      scoped_waiver = create(:event_waiver, event: event, title: "VIP Waiver", required: true, active: true,
        ticket_type_ids: [vip_type.id])
      create(:event_waiver, event: event, title: "Inactive Waiver", required: true, active: false)
      create(:event_waiver, event: event, title: "Optional Waiver", required: false, active: true)
      hold = hold_for
      link_and_open!(hold)
      link = create_claim_link!

      result = lookup(link.raw_token)

      expect(result.waiver_requirements).to eq([
        { event_id: event.id, waiver_id: active_waiver.id, title: "Active Waiver", ticket_type_ids: [],
          applicable_ticket_type_ids: [type.id] },
        { event_id: event.id, waiver_id: scoped_waiver.id, title: "VIP Waiver", ticket_type_ids: [vip_type.id],
          applicable_ticket_type_ids: [] }
      ])
    end

    it "resolves applicable_ticket_type_ids for pass included eligible nights even when direct allocations are sold out" do
      event_b = create(:event, :published, organization: organization, max_capacity: 50)
      event_c = create(:event, :published, organization: organization, max_capacity: 50)
      cancelled_night = create(:event, :cancelled, organization: organization, max_capacity: 50)

      pass_type = create(:ticket_type, event: event, name: "Series Pass", price_cents: 12_000,
        quantity_available: 10, is_pass: true)
      pass_type.ticket_type_included_events.create!(included_event: event_b, position: 0)
      pass_type.ticket_type_included_events.create!(included_event: cancelled_night, position: 1)

      direct_b_type = create(:ticket_type, event: event_b, name: "Night B GA", price_cents: 5000, quantity_available: 10)
      vip_b_type = create(:ticket_type, event: event_b, name: "Night B VIP", price_cents: 9000, quantity_available: 10)
      direct_c_type = create(:ticket_type, event: event_c, name: "Night C GA", price_cents: 5000, quantity_available: 10)

      b_event_wide_waiver = create(:event_waiver, event: event_b, title: "Night B General Waiver",
        required: true, active: true, ticket_type_ids: [])
      b_vip_waiver = create(:event_waiver, event: event_b, title: "Night B VIP Waiver",
        required: true, active: true, ticket_type_ids: [vip_b_type.id])
      create(:event_waiver, event: cancelled_night, title: "Cancelled Night Waiver",
        required: true, active: true, ticket_type_ids: [])

      pass_hold = hold_for(pass_type, quantity: 4)
      direct_b_hold = hold_for(direct_b_type, quantity: 1)
      direct_c_hold = hold_for(direct_c_type, quantity: 4)

      series = create(:event_series, organization: organization, events: [event, event_b, event_c])
      series_pkg = organization.sponsor_packages.create!(
        name: "Series Pass Pkg", sponsor: sponsor, event_series: series,
        claim_deadline_at: 3.days.from_now.change(usec: 0)
      )
      series_mgr = Sponsors::PackageManager.new(series_pkg, actor: actor)
      series_mgr.link!(pass_hold)
      series_mgr.link!(direct_b_hold)
      series_mgr.link!(direct_c_hold)
      series_mgr.open!
      direct_b_hold.update_columns(issued_quantity: 1)

      link = Sponsors::ClaimLinkManager.create!(SponsorPackage.find(series_pkg.id), actor: actor)
      result = lookup(link.raw_token)

      expect(result.lines.map { |l| l[:ticket_type_id] }).to contain_exactly(pass_type.id, direct_c_type.id)
      expect(result.waiver_requirements).to eq([
        {
          event_id: event_b.id,
          waiver_id: b_event_wide_waiver.id,
          title: "Night B General Waiver",
          ticket_type_ids: [],
          applicable_ticket_type_ids: [pass_type.id, direct_b_type.id].sort
        },
        {
          event_id: event_b.id,
          waiver_id: b_vip_waiver.id,
          title: "Night B VIP Waiver",
          ticket_type_ids: [vip_b_type.id],
          applicable_ticket_type_ids: []
        }
      ])
    end

    it "rechecks credentials under lock before committing an unseen-key tombstone on concurrent revocation" do
      hold = hold_for
      link_and_open!(hold)
      link = create_claim_link!

      allow(described_class).to receive(:insert_unseen_tombstone).and_wrap_original do |orig, pkg, l, digest|
        SponsorClaimLink.where(id: l.id).update_all(revoked_at: Time.current)
        orig.call(pkg, l, digest)
      end

      expect {
        described_class.lookup(link.raw_token, idempotency_key: "concurrent-revoked-unseen")
      }.to raise_error(Sponsors::PackageManager::Invalid, /revoked/)

      expect(SponsorClaim.count).to eq(0)
    end
  end

  describe ".claim" do
    it "issues orders atomically for one recipient" do
      hold = hold_for
      link_and_open!(hold)
      link = create_claim_link!

      result = claim(link.raw_token, recipients: [recipient("Ana Cruz", "ana@test.com", [hold, 2])])

      expect(result.replayed).to be(false)
      expect(result.blind_receipt.size).to eq(1)
      expect(result.blind_receipt.first).to include("ordinal" => 1, "order_count" => 1, "ticket_count" => 2)

      order = Order.find_by(sponsor_claim_id: SponsorClaim.last.id)
      expect(order).to have_attributes(source: "sponsor_claim", total_cents: 0, buyer_name: "Ana Cruz",
        buyer_email: "ana@test.com", sponsor_claim_recipient_ordinal: 1)
      expect(order.tickets.count).to eq(2)
      expect(hold.reload.issued_quantity).to eq(2)
    end

    it "replays the same key/payload with the blind receipt" do
      hold = hold_for
      link_and_open!(hold)
      link = create_claim_link!
      recipients = [recipient("Ana Cruz", "ana@test.com", [hold, 2])]

      result1 = claim(link.raw_token, recipients: recipients)
      result2 = claim(link.raw_token, recipients: recipients)

      expect(result2.replayed).to be(true)
      expect(result2.blind_receipt).to eq(result1.blind_receipt)
      expect(Order.where(source: "sponsor_claim").count).to eq(1)
    end

    it "raises ClaimConflict on same key with different payload" do
      hold = hold_for
      link_and_open!(hold)
      link = create_claim_link!

      claim(link.raw_token, recipients: [recipient("Ana Cruz", "ana@test.com", [hold, 2])])

      expect {
        claim(link.raw_token, recipients: [recipient("Ben Reyes", "ben@test.com", [hold, 1])])
      }.to raise_error(Sponsors::ClaimService::ClaimConflict, /different details/)
    end

    it "issues for multiple recipients across events" do
      event2 = create(:event, :published, organization: organization, max_capacity: 50)
      type2 = create(:ticket_type, event: event2, name: "VIP", price_cents: 10000, quantity_available: 10)
      hold1 = hold_for(type, quantity: 10)
      hold2 = hold_for(type2, quantity: 10)

      pkg = organization.sponsor_packages.create!(name: "Multi Pkg", sponsor: sponsor, event_series: create(:event_series, organization: organization, events: [event, event2]),
        claim_deadline_at: 3.days.from_now.change(usec: 0))
      mgr = Sponsors::PackageManager.new(pkg, actor: actor)
      mgr.link!(hold1)
      mgr.link!(hold2)
      mgr.open!

      link = Sponsors::ClaimLinkManager.create!(SponsorPackage.find(pkg.id), actor: actor)

      result = described_class.claim(
        raw_token: link.raw_token, idempotency_key: "multi-1",
        recipients: [
          { name: "Ana", email: "ana@test.com", lines: [
            { allocation_id: hold1.id, quantity: 2 },
            { allocation_id: hold2.id, quantity: 1 }
          ] },
          { name: "Ben", email: "ben@test.com", lines: [
            { allocation_id: hold1.id, quantity: 1 }
          ] }
        ], lines: []
      )

      expect(result.replayed).to be(false)
      expect(result.blind_receipt.size).to eq(2)
      orders = Order.where(source: "sponsor_claim").order(:id)
      expect(orders.count).to eq(3)
      expect(orders.map(&:event_id).uniq.sort).to eq([event.id, event2.id].sort)
    end

    it "rolls back all orders, tickets, holds, access records, and deliveries when a later recipient fails checkout" do
      event2 = create(:event, :published, organization: organization, max_capacity: 50, age_restriction: :twenty_one_plus)
      type2 = create(:ticket_type, event: event2, name: "21+ VIP", price_cents: 10000, quantity_available: 10)
      hold1 = hold_for(type, quantity: 5)
      hold2 = hold_for(type2, quantity: 5)
      series = create(:event_series, organization: organization, events: [event, event2])
      pkg = organization.sponsor_packages.create!(
        name: "Rollback Pkg", sponsor: sponsor, event_series: series,
        claim_deadline_at: 3.days.from_now.change(usec: 0)
      )
      mgr = Sponsors::PackageManager.new(pkg, actor: actor)
      mgr.link!(hold1)
      mgr.link!(hold2)
      mgr.open!
      link = Sponsors::ClaimLinkManager.create!(SponsorPackage.find(pkg.id), actor: actor)

      allow(AgeRestrictions::Resolver).to receive(:enforcement_enabled?).and_return(true)

      expect {
        described_class.claim(
          raw_token: link.raw_token,
          idempotency_key: "rollback-multi",
          recipients: [
            recipient("Ana", "ana@test.com", [hold1, 2]),
            recipient("Ben", "ben@test.com", [hold2, 1])
          ],
          lines: []
        )
      }.to raise_error(Commerce::OrderCreator::AgeConfirmationRefreshRequired)

      expect(Order.where(source: "sponsor_claim").count).to eq(0)
      expect(OrderItem.count).to eq(0)
      expect(Ticket.count).to eq(0)
      expect(CheckoutAttempt.count).to eq(0)
      expect(hold1.reload.issued_quantity).to eq(0)
      expect(hold2.reload.issued_quantity).to eq(0)
      expect(MessageDelivery.count).to eq(0)
    end

    it "rejects cross-package line IDs" do
      hold = hold_for
      link_and_open!(hold)
      link = create_claim_link!

      other_pkg = organization.sponsor_packages.create!(name: "Other", sponsor: sponsor, event: event,
        claim_deadline_at: 3.days.from_now)
      other_hold = hold_for(quantity: 5)
      Sponsors::PackageManager.new(other_pkg, actor: actor).link!(other_hold)

      expect {
        claim(link.raw_token, recipients: [recipient("Ana", "ana@test.com", [other_hold, 1])])
      }.to raise_error(Sponsors::PackageManager::Invalid)
    end

    it "rejects when deadline has passed" do
      hold = hold_for
      link_and_open!(hold)
      link = create_claim_link!

      travel_to(4.days.from_now) do
        expect {
          claim(link.raw_token, recipients: [recipient("Ana", "ana@test.com", [hold, 1])])
        }.to raise_error(Sponsors::PackageManager::Invalid, /deadline|expired/)
      end
    end

    it "rejects after policy switch off" do
      hold = hold_for
      link_and_open!(hold)
      link = create_claim_link!
      allow(LaunchCapabilities).to receive(:enabled?).with(:sponsor_public_claims, anything).and_return(false)

      expect {
        claim(link.raw_token, recipients: [recipient("Ana", "ana@test.com", [hold, 1])])
      }.to raise_error(Sponsors::PackageManager::Invalid, /not available/)
    end

    it "issues with two names sharing one email address" do
      hold = hold_for
      link_and_open!(hold)
      link = create_claim_link!

      result = claim(link.raw_token, recipients: [
        recipient("Ana Cruz", "shared@test.com", [hold, 1]),
        recipient("Ben Cruz", "shared@test.com", [hold, 1])
      ])

      expect(result.blind_receipt.size).to eq(2)
      orders = Order.where(source: "sponsor_claim").order(:id)
      expect(orders.map(&:buyer_name)).to eq(["Ana Cruz", "Ben Cruz"])
      expect(orders.map(&:buyer_email).uniq).to eq(["shared@test.com"])
    end

    it "records the audit without personal details" do
      hold = hold_for
      link_and_open!(hold)
      link = create_claim_link!

      claim(link.raw_token, recipients: [recipient("Ana Cruz", "ana@secret.test", [hold, 1])])

      audit = AuditLog.find_by!(action: "sponsor_package.claim_issued")
      expect(audit.metadata.to_json).not_to include("ana@secret.test", "Ana Cruz")
      expect(audit.metadata).to include("recipient_count" => 1, "issued_order_count" => 1)
    end

    it "issues hidden and pre-sale types on a published event" do
      type.update!(visibility: "hidden", sales_start_at: 1.week.from_now)
      hold = hold_for
      link_and_open!(hold)
      link = create_claim_link!

      result = claim(link.raw_token, recipients: [recipient("Ana", "ana@test.com", [hold, 1])])
      expect(result.replayed).to be(false)
      expect(Order.where(source: "sponsor_claim").count).to eq(1)
    end

    it "releases lease on transient errors so the same key can retry" do
      hold = hold_for(quantity: 5)
      link_and_open!(hold)
      link = create_claim_link!

      # Pass precheck and attempt creation, then toggle policy off before locked credential check inside issuance
      allow(LaunchCapabilities).to receive(:enabled?).with(:sponsor_public_claims, anything).and_return(true, true, false)
      expect {
        claim(link.raw_token, recipients: [recipient("Ana", "ana@test.com", [hold, 1])])
      }.to raise_error(Sponsors::PackageManager::Invalid, /not available/)

      claim_record = SponsorClaim.last
      expect(claim_record.status_processing?).to be(true)
      expect(claim_record.lease_owner_digest).to be_nil
    end

    it "rejects revoked links before creating a processing attempt or returning ClaimConflict" do
      hold = hold_for(quantity: 5)
      link_and_open!(hold)
      link = create_claim_link!

      # Commit an attempt while the link is live
      claim(link.raw_token, key: "existing-before-revoke", recipients: [recipient("Ana", "ana@test.com", [hold, 1])])
      initial_claim_count = SponsorClaim.count
      expect(initial_claim_count).to eq(1)

      link.revoke!

      # New key on revoked link must NOT create a stray processing row
      expect {
        claim(link.raw_token, key: "brand-new-after-revoke", recipients: [recipient("Ben", "ben@test.com", [hold, 1])])
      }.to raise_error(Sponsors::PackageManager::Invalid, /revoked/)
      expect(SponsorClaim.count).to eq(initial_claim_count)

      # Existing key with differing payload on revoked link must fail credential check (NOT ClaimConflict)
      expect {
        claim(link.raw_token, key: "existing-before-revoke", recipients: [recipient("Ben", "ben@test.com", [hold, 2])])
      }.to raise_error(Sponsors::PackageManager::Invalid, /revoked/)
      expect(SponsorClaim.count).to eq(initial_claim_count)
    end

    it "rolls back all recipients atomically if a later recipient's order expires before completing, while no-delay succeeds" do
      hold = hold_for(quantity: 5)
      link_and_open!(hold)
      link = create_claim_link!
      recipients_list = [
        recipient("Ana", "ana@test.com", [hold, 2]),
        recipient("Ben", "ben@test.com", [hold, 1])
      ]

      # Advance clock past the 1-minute free hold deadline right before the 2nd order completes
      complete_calls = 0
      allow(Commerce::OrderLifecycle).to receive(:complete!).and_wrap_original do |orig, *args, **kwargs|
        complete_calls += 1
        if complete_calls == 2
          travel(2.minutes)
        end
        orig.call(*args, **kwargs)
      end

      expect {
        claim(link.raw_token, key: "two-recip-hold-expiry", recipients: recipients_list)
      }.to raise_error(Commerce::OrderCreator::TransientCheckoutError, /did not complete/)

      expect(Order.where(source: "sponsor_claim").count).to eq(0)
      expect(Ticket.count).to eq(0)
      expect(ReconciliationException.count).to eq(0)
      expect(hold.reload.issued_quantity).to eq(0)

      # Without delay, the 2-recipient claim completes atomically and issues both orders
      allow(Commerce::OrderLifecycle).to receive(:complete!).and_call_original
      travel_back
      result = claim(link.raw_token, key: "two-recip-hold-expiry", recipients: recipients_list)
      expect(result.replayed).to be(false)
      expect(result.blind_receipt.size).to eq(2)
      orders = Order.where(source: "sponsor_claim").order(:id)
      expect(orders.count).to eq(2)
      expect(orders).to all(be_completed)
      expect(orders.map { |o| o.tickets.where(parent_ticket_id: nil).count }).to eq([2, 1])
      expect(hold.reload.issued_quantity).to eq(3)
    end

    it "issues two ticket types in one selling event per recipient" do
      type2 = create(:ticket_type, event: event, name: "VIP", price_cents: 10000, quantity_available: 10)
      hold1 = hold_for(type, quantity: 10)
      hold2 = hold_for(type2, quantity: 10)
      link_and_open!(hold1, hold2)
      link = create_claim_link!

      result = claim(link.raw_token, recipients: [
        { name: "Ana", email: "ana@test.com", lines: [
          { allocation_id: hold1.id, quantity: 2 },
          { allocation_id: hold2.id, quantity: 1 }
        ] }
      ])

      expect(result.blind_receipt.first).to include("ticket_count" => 3, "order_count" => 1)
      order = Order.find_by(source: "sponsor_claim")
      expect(order.order_items.count).to eq(2)
    end

    it "includes passes from included events" do
      hold = hold_for
      link_and_open!(hold)
      link = create_claim_link!

      result = claim(link.raw_token, recipients: [recipient("Ana", "ana@test.com", [hold, 1])])
      expect(result.replayed).to be(false)
      expect(Order.where(source: "sponsor_claim").count).to eq(1)
    end

    it "rejects blank and control-character tokens via find_by_token" do
      expect(SponsorClaimLink.find_by_token("")).to be_nil
      expect(SponsorClaimLink.find_by_token(nil)).to be_nil
      expect(SponsorClaimLink.find_by_token("valid\x00injected")).to be_nil
      expect(SponsorClaimLink.find_by_token(123)).to be_nil
    end

    it "gates delivery eligibility when policy is off" do
      hold = hold_for
      link_and_open!(hold)
      link = create_claim_link!

      result = claim(link.raw_token, recipients: [recipient("Ana", "ana@test.com", [hold, 1])])
      order = Order.find_by(sponsor_claim_id: SponsorClaim.last.id)

      expect(described_class.delivery_eligible?(order)).to be(true)

      allow(LaunchCapabilities).to receive(:enabled?).with(:sponsor_public_claims, anything).and_return(false)
      expect(described_class.delivery_eligible?(order)).to be(false)
    end

    it "gates delivery eligibility when link is revoked" do
      hold = hold_for
      link_and_open!(hold)
      link = create_claim_link!

      claim(link.raw_token, recipients: [recipient("Ana", "ana@test.com", [hold, 1])])
      order = Order.find_by(sponsor_claim_id: SponsorClaim.last.id)

      expect(described_class.delivery_eligible?(order)).to be(true)

      link.revoke!
      expect(described_class.delivery_eligible?(order)).to be(false)
    end

    it "does not gate delivery for non-sponsor-claim orders" do
      order = build(:order, source: "online")
      expect(described_class.delivery_eligible?(order)).to be(false)
    end

    it "enforces rotation guards on ClaimLinkManager" do
      hold = hold_for
      link_and_open!(hold)
      create_claim_link!

      allow(LaunchCapabilities).to receive(:enabled?).with(:sponsor_public_claims, anything).and_return(false)
      expect {
        Sponsors::ClaimLinkManager.rotate!(SponsorPackage.find(package.id), actor: actor)
      }.to raise_error(Sponsors::PackageManager::Invalid, /not available/)
    end

    it "rebinds a retried processing claim to the rotated link so replay and delivery use the new link" do
      hold = hold_for(quantity: 5)
      link_and_open!(hold)
      link_a = create_claim_link!

      # Trigger a concurrent transient non-fenced failure (policy switched off after attempt creation)
      # that leaves a processing claim on link A
      recipients = [recipient("Ana", "ana@test.com", [hold, 2])]
      allow(LaunchCapabilities).to receive(:enabled?).with(:sponsor_public_claims, anything).and_return(true, true, false)
      expect {
        claim(link_a.raw_token, key: "retry-rotate-1", recipients: recipients)
      }.to raise_error(Sponsors::PackageManager::Invalid, /not available/)

      claim_record = SponsorClaim.last
      expect(claim_record.status_processing?).to be(true)
      expect(claim_record.sponsor_claim_link_id).to eq(link_a.id)

      # Re-enable policy, rotate link A -> link B, and retry with the same key
      allow(LaunchCapabilities).to receive(:enabled?).with(:sponsor_public_claims, anything).and_return(true)
      link_b = Sponsors::ClaimLinkManager.rotate!(SponsorPackage.find(package.id), actor: actor)

      result = claim(link_b.raw_token, key: "retry-rotate-1", recipients: recipients)
      expect(result.replayed).to be(false)
      expect(claim_record.reload.sponsor_claim_link_id).to eq(link_b.id)

      replay = claim(link_b.raw_token, key: "retry-rotate-1", recipients: recipients)
      expect(replay.replayed).to be(true)
      expect(replay.blind_receipt).to eq(result.blind_receipt)

      order = Order.find_by!(sponsor_claim_id: claim_record.id)
      expect(described_class.delivery_eligible?(order)).to be(true)
    end

    it "projects age acknowledgement per order for multi-event and partial-type restricted packages" do
      event.update!(age_restriction: :twenty_one_plus)
      event2 = create(:event, :published, organization: organization, max_capacity: 50, age_restriction: :eighteen_plus)
      type2 = create(:ticket_type, event: event2, name: "18+ GA", price_cents: 5000, quantity_available: 10)
      hold1 = hold_for(type, quantity: 10)
      hold2 = hold_for(type2, quantity: 10)
      series = create(:event_series, organization: organization, events: [event, event2])
      pkg = organization.sponsor_packages.create!(
        name: "Age Multi Pkg", sponsor: sponsor, event_series: series,
        claim_deadline_at: 3.days.from_now.change(usec: 0)
      )
      mgr = Sponsors::PackageManager.new(pkg, actor: actor)
      mgr.link!(hold1)
      mgr.link!(hold2)
      mgr.open!
      link = Sponsors::ClaimLinkManager.create!(SponsorPackage.find(pkg.id), actor: actor)

      allow(AgeRestrictions::Resolver).to receive(:enforcement_enabled?).and_return(true)

      # Claim across both restricted events
      event1_rule_version = event.reload.age_rule_version
      event2_rule_version = event2.reload.age_rule_version
      combined_ack = {
        confirmed: true,
        scope: [
          { selling_ticket_type_id: type.id, admission_event_id: event.id, min_age: 21, rule_version: event1_rule_version, disclosure_version: "age-photo-id-v1" },
          { selling_ticket_type_id: type2.id, admission_event_id: event2.id, min_age: 18, rule_version: event2_rule_version, disclosure_version: "age-photo-id-v1" }
        ]
      }
      result = described_class.claim(
        raw_token: link.raw_token, idempotency_key: "age-both-events",
        recipients: [recipient("Ana", "ana@test.com", [hold1, 1], [hold2, 1])],
        lines: [], age_acknowledgement: combined_ack
      )
      expect(result.replayed).to be(false)
      expect(Order.where(source: "sponsor_claim", event: event).sole.age_acknowledgement_scope.size).to eq(1)
      expect(Order.where(source: "sponsor_claim", event: event2).sole.age_acknowledgement_scope.size).to eq(1)

      # Claim only one of the two restricted ticket types
      partial_ack = {
        confirmed: true,
        scope: [
          { selling_ticket_type_id: type.id, admission_event_id: event.id, min_age: 21, rule_version: event1_rule_version, disclosure_version: "age-photo-id-v1" }
        ]
      }
      partial = described_class.claim(
        raw_token: link.raw_token, idempotency_key: "age-partial-type",
        recipients: [recipient("Ben", "ben@test.com", [hold1, 1])],
        lines: [], age_acknowledgement: partial_ack
      )
      expect(partial.replayed).to be(false)

      # Stale rule_version still triggers AgeConfirmationRefreshRequired
      stale_ack = {
        confirmed: true,
        scope: [
          { selling_ticket_type_id: type.id, admission_event_id: event.id, min_age: 21, rule_version: 99, disclosure_version: "age-photo-id-v1" }
        ]
      }
      expect {
        described_class.claim(
          raw_token: link.raw_token, idempotency_key: "age-stale-rule",
          recipients: [recipient("Cara", "cara@test.com", [hold1, 1])],
          lines: [], age_acknowledgement: stale_ack
        )
      }.to raise_error(Commerce::OrderCreator::AgeConfirmationRefreshRequired)
    end

    it "projects multi-night pass age requirements across all included admission nights" do
      pass_event = create(:event, :published, organization: organization, title: "Festival Passes", max_capacity: 50)
      night1 = create(:event, :published, organization: organization, title: "Night 1", max_capacity: 50, age_restriction: :twenty_one_plus)
      night2 = create(:event, :published, organization: organization, title: "Night 2", max_capacity: 50, age_restriction: :eighteen_plus)
      series = create(:event_series, organization: organization, events: [pass_event, night1, night2])
      pass_type = create(:ticket_type, event: pass_event, name: "2-Night Pass", price_cents: 9000,
        quantity_available: 10, is_pass: true)
      pass_type.ticket_type_included_events.create!(included_event: night1)
      pass_type.ticket_type_included_events.create!(included_event: night2)

      pass_hold = hold_for(pass_type, quantity: 5)
      pkg = organization.sponsor_packages.create!(
        name: "Pass Age Pkg", sponsor: sponsor, event_series: series,
        claim_deadline_at: 3.days.from_now.change(usec: 0)
      )
      mgr = Sponsors::PackageManager.new(pkg, actor: actor)
      mgr.link!(pass_hold)
      mgr.open!
      link = Sponsors::ClaimLinkManager.create!(SponsorPackage.find(pkg.id), actor: actor)

      allow(AgeRestrictions::Resolver).to receive(:enforcement_enabled?).and_return(true)

      lookup_result = described_class.lookup(link.raw_token)
      expect(lookup_result.age_requirements.size).to eq(2)
      expect(lookup_result.age_requirements.map { |e| [e["selling_ticket_type_id"], e["admission_event_id"], e["min_age"]] })
        .to contain_exactly([pass_type.id, night1.id, 21], [pass_type.id, night2.id, 18])

      pass_ack = {
        confirmed: true,
        scope: lookup_result.age_requirements.map do |entry|
          entry.slice("selling_ticket_type_id", "admission_event_id", "min_age", "rule_version", "disclosure_version")
        end
      }
      result = described_class.claim(
        raw_token: link.raw_token, idempotency_key: "age-pass-multi-night",
        recipients: [recipient("Ana", "ana@test.com", [pass_hold, 1])],
        lines: [], age_acknowledgement: pass_ack
      )
      expect(result.replayed).to be(false)
      order = Order.where(source: "sponsor_claim", event: pass_event).sole
      expect(order.age_acknowledgement_scope.size).to eq(2)
      expect(order.age_acknowledgement_scope.map { |e| e["admission_event_id"] })
        .to contain_exactly(night1.id, night2.id)
    end

    it "accepts a multi-order claim whose union age scope exceeds 100 entries when each order scope is <= 100" do
      pass_event = create(:event, :published, organization: organization, title: "Series Passes", max_capacity: 100)
      nights = Array.new(11) do |idx|
        create(:event, :published, organization: organization, title: "Night #{idx + 1}",
          max_capacity: 50, age_restriction: :eighteen_plus)
      end
      series = create(:event_series, organization: organization, events: [pass_event, *nights])
      pkg = organization.sponsor_packages.create!(
        name: "Big Series Pass Pkg", sponsor: sponsor, event_series: series,
        claim_deadline_at: 3.days.from_now.change(usec: 0)
      )
      mgr = Sponsors::PackageManager.new(pkg, actor: actor)

      holds = Array.new(10) do |idx|
        pass_tt = create(:ticket_type, event: pass_event, name: "All-Nights Pass #{idx + 1}",
          price_cents: 5000, quantity_available: 10, is_pass: true)
        nights.each { |night| pass_tt.ticket_type_included_events.create!(included_event: night) }
        h = hold_for(pass_tt, quantity: 5)
        mgr.link!(h)
        h
      end
      mgr.open!
      link = Sponsors::ClaimLinkManager.create!(SponsorPackage.find(pkg.id), actor: actor)

      allow(AgeRestrictions::Resolver).to receive(:enforcement_enabled?).and_return(true)

      lookup_result = described_class.lookup(link.raw_token)
      # 10 pass types * 11 restricted admission nights = 110 union entries (> 100 per-order cap)
      expect(lookup_result.age_requirements.size).to eq(110)

      claim_ack = {
        confirmed: true,
        scope: lookup_result.age_requirements.map do |entry|
          entry.slice("selling_ticket_type_id", "admission_event_id", "min_age", "rule_version", "disclosure_version")
        end
      }
      recipients_payload = holds.each_with_index.map do |h, idx|
        recipient("Guest #{idx + 1}", "guest#{idx + 1}@test.com", [h, 1])
      end

      result = described_class.claim(
        raw_token: link.raw_token, idempotency_key: "age-union-over-100",
        recipients: recipients_payload, lines: [], age_acknowledgement: claim_ack
      )
      expect(result.replayed).to be(false)
      orders = Order.where(source: "sponsor_claim")
      expect(orders.count).to eq(10)
      orders.each do |order|
        expect(order.age_acknowledgement_scope.size).to eq(11)
      end
    end

    it "accepts a multi-order claim whose union age scope exceeds 500 entries when each order scope is <= 100" do
      pass_event = create(:event, :published, organization: organization, title: "Mega Series Passes", max_capacity: 500)
      nights = Array.new(11) do |idx|
        create(:event, :published, organization: organization, title: "Mega Night #{idx + 1}",
          max_capacity: 100, age_restriction: :eighteen_plus)
      end
      series = create(:event_series, organization: organization, events: [pass_event, *nights])
      pkg = organization.sponsor_packages.create!(
        name: "Mega Series Pass Pkg", sponsor: sponsor, event_series: series,
        claim_deadline_at: 3.days.from_now.change(usec: 0)
      )
      mgr = Sponsors::PackageManager.new(pkg, actor: actor)

      # 46 pass types * 11 restricted nights = 506 union entries (> 500 previous cap)
      # Split across 6 recipients (at most 8 types = 88 entries per order, <= 100 per-order cap)
      holds = Array.new(46) do |idx|
        pass_tt = create(:ticket_type, event: pass_event, name: "Mega Pass #{idx + 1}",
          price_cents: 5000, quantity_available: 10, is_pass: true)
        nights.each { |night| pass_tt.ticket_type_included_events.create!(included_event: night) }
        h = hold_for(pass_tt, quantity: 2)
        mgr.link!(h)
        h
      end
      mgr.open!
      link = Sponsors::ClaimLinkManager.create!(SponsorPackage.find(pkg.id), actor: actor)

      allow(AgeRestrictions::Resolver).to receive(:enforcement_enabled?).and_return(true)

      lookup_result = described_class.lookup(link.raw_token)
      expect(lookup_result.age_requirements.size).to eq(506)

      claim_ack = {
        confirmed: true,
        scope: lookup_result.age_requirements.map do |entry|
          entry.slice("selling_ticket_type_id", "admission_event_id", "min_age", "rule_version", "disclosure_version")
        end
      }
      recipients_payload = holds.each_slice(8).each_with_index.map do |slice, idx|
        recipient("Mega Guest #{idx + 1}", "megaguest#{idx + 1}@test.com", *slice.map { |h| [h, 1] })
      end

      result = described_class.claim(
        raw_token: link.raw_token, idempotency_key: "age-union-over-500",
        recipients: recipients_payload, lines: [], age_acknowledgement: claim_ack
      )
      expect(result.replayed).to be(false)
      orders = Order.where(source: "sponsor_claim")
      expect(orders.count).to eq(6)
      orders.each do |order|
        expect(order.age_acknowledgement_scope.size).to be <= AgeRestrictions::Acknowledgement::MAX_SCOPE_ENTRIES
      end
    end

    it "fences delayed original requests after a definitive refusal by marking the claim terminally rejected" do
      hold = hold_for(quantity: 1)
      link_and_open!(hold)
      link = create_claim_link!

      # Insufficient stock raises NotIssuedInvalid and commits status: :rejected
      expect {
        claim(link.raw_token, key: "fenced-stock-key",
          recipients: [recipient("Ana", "ana@test.com", [hold, 2])])
      }.to raise_error(described_class::NotIssuedInvalid, /not enough tickets/)

      fenced_claim = SponsorClaim.last
      expect(fenced_claim).to be_status_rejected
      expect(fenced_claim.lease_owner_digest).to be_nil
      expect(Order.where(source: "sponsor_claim").count).to eq(0)

      # Even after stock is replenished, a delayed original request with the same key CANNOT issue
      hold.update_columns(quantity: 5)
      expect {
        claim(link.raw_token, key: "fenced-stock-key",
          recipients: [recipient("Ana", "ana@test.com", [hold, 2])])
      }.to raise_error(described_class::NotIssuedInvalid, /rejected/)
      expect(Order.where(source: "sponsor_claim").count).to eq(0)
    end

    it "fences removed/unlinked holds during issuance as rejected and raises NotIssuedInvalid" do
      hold1 = hold_for(quantity: 5)
      hold2 = hold_for(create(:ticket_type, event: event, name: "VIP", price_cents: 8000, quantity_available: 10), quantity: 5)
      link_and_open!(hold1)
      link = create_claim_link!

      # hold2 is not linked to the package
      expect {
        claim(link.raw_token, key: "unlinked-hold-key",
          recipients: [recipient("Ana", "ana@test.com", [hold2, 1])])
      }.to raise_error(described_class::NotIssuedInvalid, /not linked to the package/)

      fenced_claim = SponsorClaim.last
      expect(fenced_claim).to be_status_rejected
      expect(Order.where(source: "sponsor_claim").count).to eq(0)
    end

    it "resolves pending attempts via lookup and fences unseen keys with a rejected tombstone" do
      hold = hold_for(quantity: 5)
      link_and_open!(hold)
      link = create_claim_link!

      # 1. Unseen key -> lookup inserts rejected tombstone and returns not_issued
      unseen = described_class.lookup(link.raw_token, idempotency_key: "never-arrived-key")
      expect(unseen.pending_attempt).to eq({ "status" => "not_issued" })

      # Delayed original request with that key is permanently fenced and creates zero orders
      expect {
        claim(link.raw_token, key: "never-arrived-key",
          recipients: [recipient("Ana", "ana@test.com", [hold, 1])])
      }.to raise_error(described_class::ClaimConflict)
      expect(Order.where(source: "sponsor_claim").count).to eq(0)

      # 2. Committed claim -> lookup returns completed with blind receipt (same link)
      issued = claim(link.raw_token, key: "committed-key",
        recipients: [recipient("Ana", "ana@test.com", [hold, 2])])
      resolved = described_class.lookup(link.raw_token, idempotency_key: "committed-key")
      expect(resolved.pending_attempt).to eq({ "status" => "completed", "receipt" => issued.blind_receipt })

      # 3. Rotated link -> lookup returns unknown for claim committed under old link
      rotated_link = Sponsors::ClaimLinkManager.rotate!(SponsorPackage.find(package.id), actor: actor)
      cross_link = described_class.lookup(rotated_link.raw_token, idempotency_key: "committed-key")
      expect(cross_link.pending_attempt).to eq({ "status" => "unknown" })

      # 4. Processing claim -> lookup returns processing
      proc_key = "still-processing-key"
      SponsorClaim.create!(
        sponsor_package: package,
        sponsor_claim_link: rotated_link,
        claim_key_digest: described_class.claim_key_digest_for(package, proc_key),
        request_digest: Digest::SHA256.hexdigest("proc"),
        status: :processing,
        lease_owner_digest: Digest::SHA256.hexdigest("owner"),
        lease_expires_at: 2.minutes.from_now
      )
      in_flight = described_class.lookup(rotated_link.raw_token, idempotency_key: proc_key)
      expect(in_flight.pending_attempt).to eq({ "status" => "processing" })
    end

    it "reloads claim and releases lease when audit write fails after complete!" do
      hold = hold_for
      link_and_open!(hold)
      link = create_claim_link!

      allow(AuditLogger).to receive(:record!).and_call_original
      allow(AuditLogger).to receive(:record!).with(hash_including(action: "sponsor_package.claim_issued"))
        .and_raise(RuntimeError, "audit write failed")

      expect {
        claim(link.raw_token, key: "audit-fail-1", recipients: [recipient("Ana", "ana@test.com", [hold, 1])])
      }.to raise_error(RuntimeError, "audit write failed")

      claim_record = SponsorClaim.last
      expect(claim_record.status_processing?).to be(true)
      expect(claim_record.lease_owner_digest).to be_nil
      expect(claim_record.lease_expires_at).to be_nil
    end

    it "does not allow a stale owner to clear a successor's lease" do
      hold = hold_for
      link_and_open!(hold)
      link = create_claim_link!

      owner_a = Digest::SHA256.hexdigest("owner-a")
      owner_b = Digest::SHA256.hexdigest("owner-b")
      claim_record = SponsorClaim.create!(
        sponsor_package: package, sponsor_claim_link: link,
        claim_key_digest: Digest::SHA256.hexdigest("k1"),
        request_digest: Digest::SHA256.hexdigest("r1"),
        lease_owner_digest: owner_a, lease_expires_at: 2.minutes.from_now, status: :processing
      )
      stale_handle = SponsorClaim.find(claim_record.id)

      # Successor B takes over in DB
      claim_record.update!(lease_owner_digest: owner_b, lease_expires_at: 2.minutes.from_now)

      expect(stale_handle.release_lease!(owner_a)).to be(false)
      expect(claim_record.reload.lease_owner_digest).to eq(owner_b)

      # Original owner B can still release its own lease
      expect(claim_record.release_lease!(owner_b)).to be(true)
      expect(claim_record.reload.lease_owner_digest).to be_nil
    end

    it "handles claim-link lifecycle: rotation, close+reopen, deadline extend, expired reveal, and secret bounds" do
      hold = hold_for
      link_and_open!(hold)
      link1 = create_claim_link!
      old_token = link1.raw_token

      # Rotation invalidates old token and issues working new token
      link2 = Sponsors::ClaimLinkManager.rotate!(SponsorPackage.find(package.id), actor: actor)
      expect { lookup(old_token) }.to raise_error(Sponsors::PackageManager::Invalid, /revoked/)
      expect(lookup(link2.raw_token).package[:id]).to eq(package.id)

      # Extending deadline updates active link expiry
      new_deadline = 5.days.from_now.change(usec: 0)
      manager.extend!(new_deadline)
      expect(link2.reload.expires_at).to eq(new_deadline)

      # Expired link is rejected by organizer reveal
      link2.update_columns(expires_at: 1.hour.ago)
      expect {
        Sponsors::ClaimLinkManager.reveal(SponsorPackage.find(package.id), actor: actor)
      }.to raise_error(Sponsors::PackageManager::Invalid, /expired/)
      link2.update_columns(expires_at: new_deadline)

      # Mismatched historical signing key is surfaced as organizer-facing Invalid error
      allow(link2).to receive(:raw_token).and_return("wrong-derived-token")
      allow_any_instance_of(SponsorClaimLink).to receive(:raw_token).and_return("wrong-derived-token")
      expect {
        Sponsors::ClaimLinkManager.reveal(SponsorPackage.find(package.id), actor: actor)
      }.to raise_error(Sponsors::PackageManager::Invalid, /missing or mismatched/)
      allow_any_instance_of(SponsorClaimLink).to receive(:raw_token).and_call_original

      # Closing and reopening package revokes active link and does not restore it
      token_before_close = link2.raw_token
      manager.close!
      manager.open!
      expect(SponsorPackage.find(package.id).sponsor_claim_links.active).to be_empty
      expect { lookup(token_before_close) }.to raise_error(Sponsors::PackageManager::Invalid, /revoked/)

      # Secret version bounds reject out-of-range 32-bit values
      invalid_link = package.sponsor_claim_links.build(generation: 99, expires_at: 2.days.from_now, secret_version: 2_147_483_648)
      expect(invalid_link).not_to be_valid
      expect(invalid_link.errors[:secret_version]).to be_present

      allow(Rails).to receive(:env).and_return(ActiveSupport::StringInquirer.new("production"))
      with_env = ENV.to_h
      begin
        ENV["SPONSOR_CLAIM_LINK_SECRET_VERSION"] = "2147483648"
        expect(SponsorClaimLink.configured?).to be(false)
      ensure
        ENV.replace(with_env)
      end
    end

    it "redacts token and recipient data from filtered parameters" do
      filtered = Rails.application.config.filter_parameters
      filter = ActiveSupport::ParameterFilter.new(filtered)
      params = { "token" => "secret-token", "recipients" => [{ "name" => "Ana", "email" => "ana@test.com" }] }
      result = filter.filter(params)
      expect(result["token"]).to eq("[FILTERED]")
      expect(result["recipients"]).to eq("[FILTERED]")
    end

    it "suppresses delivery when claim link is revoked after issuance" do
      hold = hold_for
      link_and_open!(hold)
      link = create_claim_link!

      claim(link.raw_token, recipients: [recipient("Ana", "ana@test.com", [hold, 1])])
      order = Order.find_by(sponsor_claim_id: SponsorClaim.last.id)
      delivery = MessageDelivery.find_by(order_id: order.id, template: "order_confirmation")

      expect(delivery).to be_present
      result = MessageDeliveryJob.evaluate_template_eligibility(delivery, phase: :prepare)
      expect(result[:allowed]).to be(true)

      link.revoke!
      blocked = MessageDeliveryJob.evaluate_template_eligibility(delivery, phase: :prepare)
      expect(blocked[:allowed]).to be(false)
      expect(blocked[:status]).to eq(:suppressed)
    end

    it "rejects organizer reveal when sponsor_public_claims policy is switched off even with an active link" do
      hold = hold_for
      link_and_open!(hold)
      create_claim_link!

      allow(LaunchCapabilities).to receive(:enabled?).with(:sponsor_public_claims, anything).and_return(false)

      expect {
        Sponsors::ClaimLinkManager.reveal(SponsorPackage.find(package.id), actor: actor)
      }.to raise_error(Sponsors::PackageManager::Invalid, /Public sponsor claims are currently disabled/)
    end

    it "rechecks link revocation, deadline expiry, and policy under lock during completed recovery lookup" do
      hold = hold_for(quantity: 5)
      link_and_open!(hold)
      link = create_claim_link!

      claim(link.raw_token, key: "completed-recovery-cred-check",
        recipients: [recipient("Ana", "ana@test.com", [hold, 1])])

      # Simulate concurrent link revocation committing AFTER initial lookup pre-check
      # and BEFORE resolve_existing_pending_attempt acquires the row locks.
      allow(described_class).to receive(:resolve_existing_pending_attempt).and_wrap_original do |orig, c, pkg, l|
        SponsorClaimLink.where(id: l.id).update_all(revoked_at: Time.current)
        orig.call(c, pkg, l)
      end
      expect {
        described_class.lookup(link.raw_token, idempotency_key: "completed-recovery-cred-check")
      }.to raise_error(Sponsors::PackageManager::Invalid, /revoked/)

      # Restore link and simulate concurrent deadline/link expiry during lookup
      SponsorClaimLink.where(id: link.id).update_all(revoked_at: nil)
      allow(described_class).to receive(:resolve_existing_pending_attempt).and_wrap_original do |orig, c, pkg, l|
        SponsorClaimLink.where(id: l.id).update_all(expires_at: 1.minute.ago)
        orig.call(c, pkg, l)
      end
      expect {
        described_class.lookup(link.raw_token, idempotency_key: "completed-recovery-cred-check")
      }.to raise_error(Sponsors::PackageManager::Invalid, /expired/)

      # Restore expiry and simulate concurrent policy switch-off during lookup
      SponsorClaimLink.where(id: link.id).update_all(expires_at: package.claim_deadline_at)
      allow(described_class).to receive(:resolve_existing_pending_attempt).and_wrap_original do |orig, c, pkg, l|
        allow(LaunchCapabilities).to receive(:enabled?).with(:sponsor_public_claims, anything).and_return(false)
        orig.call(c, pkg, l)
      end
      expect {
        described_class.lookup(link.raw_token, idempotency_key: "completed-recovery-cred-check")
      }.to raise_error(Sponsors::PackageManager::Invalid, /not available/)
    end

    it "durably rejects ownerless and expired processing rows on recovery lookup while keeping live leases processing" do
      hold = hold_for(quantity: 5)
      link_and_open!(hold)
      link = create_claim_link!

      # 1. Audit-write rollback leaves an ownerless processing row with zero orders
      allow(AuditLogger).to receive(:record!).and_call_original
      allow(AuditLogger).to receive(:record!).with(hash_including(action: "sponsor_package.claim_issued"))
        .and_raise(RuntimeError, "audit write failed")

      expect {
        claim(link.raw_token, key: "ownerless-audit-fail",
          recipients: [recipient("Ana", "ana@test.com", [hold, 1])])
      }.to raise_error(RuntimeError, "audit write failed")

      ownerless = SponsorClaim.find_by!(
        sponsor_package: package,
        claim_key_digest: described_class.claim_key_digest_for(package, "ownerless-audit-fail")
      )
      expect(ownerless).to be_status_processing
      expect(ownerless.lease_owner_digest).to be_nil

      # Recovery lookup durably transitions the ownerless row to rejected and replies not_issued
      ownerless_recovery = described_class.lookup(link.raw_token, idempotency_key: "ownerless-audit-fail")
      expect(ownerless_recovery.pending_attempt).to eq({ "status" => "not_issued" })
      ownerless.reload
      expect(ownerless).to be_status_rejected
      expect(ownerless.lease_owner_digest).to be_nil
      expect(ownerless.lease_expires_at).to be_nil

      # 2. Expired-lease processing row (crashed worker) transitions durably to rejected
      expired_key = "crashed-expired-lease"
      expired_claim = SponsorClaim.create!(
        sponsor_package: package,
        sponsor_claim_link: link,
        claim_key_digest: described_class.claim_key_digest_for(package, expired_key),
        request_digest: Digest::SHA256.hexdigest("expired"),
        status: :processing,
        lease_owner_digest: Digest::SHA256.hexdigest("dead-worker"),
        lease_expires_at: 1.minute.ago
      )

      expired_recovery = described_class.lookup(link.raw_token, idempotency_key: expired_key)
      expect(expired_recovery.pending_attempt).to eq({ "status" => "not_issued" })
      expired_claim.reload
      expect(expired_claim).to be_status_rejected
      expect(expired_claim.lease_owner_digest).to be_nil
      expect(expired_claim.lease_expires_at).to be_nil

      # 3. Live-leased processing row remains processing
      live_key = "live-worker-lease"
      live_claim = SponsorClaim.create!(
        sponsor_package: package,
        sponsor_claim_link: link,
        claim_key_digest: described_class.claim_key_digest_for(package, live_key),
        request_digest: Digest::SHA256.hexdigest("live"),
        status: :processing,
        lease_owner_digest: Digest::SHA256.hexdigest("live-worker"),
        lease_expires_at: 2.minutes.from_now
      )

      live_recovery = described_class.lookup(link.raw_token, idempotency_key: live_key)
      expect(live_recovery.pending_attempt).to eq({ "status" => "processing" })
      expect(live_claim.reload).to be_status_processing
    end

    it "fences cleanly as rejected when a deterministic refusal occurs after rebinding a processing claim to a rotated link" do
      hold = hold_for(quantity: 1)
      link_and_open!(hold)
      link_a = create_claim_link!
      recipients = [recipient("Ana", "ana@test.com", [hold, 2])]

      # First attempt fails transiently after attempt creation (policy off under lock) leaving a processing row bound to link_a
      allow(LaunchCapabilities).to receive(:enabled?).with(:sponsor_public_claims, anything).and_return(true, true, false)
      expect {
        claim(link_a.raw_token, key: "rebind-refusal-key", recipients: recipients)
      }.to raise_error(Sponsors::PackageManager::Invalid, /not available/)

      claim_record = SponsorClaim.last
      expect(claim_record).to be_status_processing
      expect(claim_record.sponsor_claim_link_id).to eq(link_a.id)

      # Re-enable policy and rotate link_a -> link_b.
      # Same-key retry rebinds sponsor_claim_link_id to link_b, then hits stock shortage and rolls back.
      allow(LaunchCapabilities).to receive(:enabled?).with(:sponsor_public_claims, anything).and_return(true)
      link_b = Sponsors::ClaimLinkManager.rotate!(SponsorPackage.find(package.id), actor: actor)

      expect {
        claim(link_b.raw_token, key: "rebind-refusal-key", recipients: recipients)
      }.to raise_error(described_class::NotIssuedInvalid, /not enough tickets/)

      # Post-rollback fence MUST lock a freshly loaded record and durably reject the claim
      claim_record.reload
      expect(claim_record).to be_status_rejected
      expect(claim_record.lease_owner_digest).to be_nil
      expect(Order.where(source: "sponsor_claim").count).to eq(0)
    end

    it "does not fence as rejected on transient waiver-unavailable checkout failures and allows same-key retry" do
      create(:event_waiver, event: event, required: true, active: true)
      hold = hold_for(quantity: 5)
      link_and_open!(hold)
      link = create_claim_link!
      recipients = [recipient("Ana", "ana@test.com", [hold, 1])]

      allow(WaiverSigningLink).to receive(:configured?).and_return(false)
      expect {
        claim(link.raw_token, key: "transient-waiver-key", recipients: recipients)
      }.to raise_error(Commerce::OrderCreator::TransientCheckoutError, /temporarily unavailable/)

      claim_record = SponsorClaim.last
      expect(claim_record).to be_status_processing
      expect(claim_record.lease_owner_digest).to be_nil
      expect(Order.where(source: "sponsor_claim").count).to eq(0)

      # Once waiver signing is configured again, the exact same idempotency key succeeds
      allow(WaiverSigningLink).to receive(:configured?).and_return(true)
      result = claim(link.raw_token, key: "transient-waiver-key", recipients: recipients)
      expect(result.replayed).to be(false)
      expect(claim_record.reload).to be_status_completed
      expect(Order.where(source: "sponsor_claim").count).to eq(1)
    end

    it "checks credentials before classifying already-rejected or missing-hold attempts as NotIssuedInvalid" do
      hold1 = hold_for(quantity: 1)
      unlinked_hold = hold_for(
        create(:ticket_type, event: event, name: "Unlinked VIP", price_cents: 8000, quantity_available: 10),
        quantity: 5
      )
      link_and_open!(hold1)
      link = create_claim_link!

      # Reject an attempt legitimately via stock shortage
      expect {
        claim(link.raw_token, key: "rejected-then-revoked",
          recipients: [recipient("Ana", "ana@test.com", [hold1, 2])])
      }.to raise_error(described_class::NotIssuedInvalid, /not enough tickets/)

      # Rotate link -> old link must receive plain PackageManager::Invalid (NOT NotIssuedInvalid)
      Sponsors::ClaimLinkManager.rotate!(SponsorPackage.find(package.id), actor: actor)
      expect {
        claim(link.raw_token, key: "rejected-then-revoked",
          recipients: [recipient("Ana", "ana@test.com", [hold1, 2])])
      }.to raise_error do |err|
        expect(err).to be_a(Sponsors::PackageManager::Invalid)
        expect(err).not_to be_a(described_class::NotIssuedInvalid)
        expect(err.message).to match(/revoked/)
      end

      # Missing/unlinked hold submitted with an already-revoked link fails live precheck
      # without raising NotIssuedInvalid and without creating a stray processing row
      expect {
        claim(link.raw_token, key: "unlinked-with-revoked-link",
          recipients: [recipient("Ana", "ana@test.com", [unlinked_hold, 1])])
      }.to raise_error do |err|
        expect(err).to be_a(Sponsors::PackageManager::Invalid)
        expect(err).not_to be_a(described_class::NotIssuedInvalid)
        expect(err.message).to match(/revoked/)
      end
      expect(
        SponsorClaim.find_by(
          sponsor_package: package,
          claim_key_digest: described_class.claim_key_digest_for(package, "unlinked-with-revoked-link")
        )
      ).to be_nil

      # Concurrent revocation after attempt creation and before locked issuance check also fails
      # credential check before classifying the missing hold as NotIssuedInvalid
      active_link = SponsorPackage.find(package.id).sponsor_claim_links.active.sole
      recheck_calls = 0
      allow(described_class).to receive(:recheck_credential!).and_wrap_original do |orig, l, pkg|
        recheck_calls += 1
        if recheck_calls >= 3
          SponsorClaimLink.where(id: l.id).update_all(revoked_at: Time.current)
          l.reload
        end
        orig.call(l, pkg)
      end
      expect {
        claim(active_link.raw_token, key: "unlinked-with-concurrent-revoke",
          recipients: [recipient("Ana", "ana@test.com", [unlinked_hold, 1])])
      }.to raise_error do |err|
        expect(err).to be_a(Sponsors::PackageManager::Invalid)
        expect(err).not_to be_a(described_class::NotIssuedInvalid)
        expect(err.message).to match(/revoked/)
      end
      concurrent_claim = SponsorClaim.find_by!(
        sponsor_package: package,
        claim_key_digest: described_class.claim_key_digest_for(package, "unlinked-with-concurrent-revoke")
      )
      expect(concurrent_claim).to be_status_processing
    end

    it "accepts a multi-selling-event series claim whose union age scope exceeds 2,500 entries when each order scope is <= 100" do
      selling_event1 = create(:event, :published, organization: organization, title: "Series Sales 1", max_capacity: 500)
      selling_event2 = create(:event, :published, organization: organization, title: "Series Sales 2", max_capacity: 500)
      nights = Array.new(25) do |idx|
        create(:event, :published, organization: organization, title: "Series Night #{idx + 1}",
          max_capacity: 500, age_restriction: :eighteen_plus)
      end
      series = create(:event_series, organization: organization, events: [selling_event1, selling_event2, *nights])
      pkg = organization.sponsor_packages.create!(
        name: "Multi-Event Series Pkg", sponsor: sponsor, event_series: series,
        claim_deadline_at: 3.days.from_now.change(usec: 0)
      )

      # 13 recipients * 2 selling events * 4 pass types * 25 restricted nights = 2,600 union entries (> 2,500)
      # Each (recipient, selling_event) order has 4 * 25 = 100 entries (<= MAX_SCOPE_ENTRIES = 100).
      now = Time.current
      holds_by_event = [selling_event1, selling_event2].map do |selling_ev|
        Array.new(52) do |idx|
          pass_tt = create(:ticket_type, event: selling_ev, name: "#{selling_ev.title} Pass #{idx + 1}",
            price_cents: 5000, quantity_available: 10, is_pass: true)
          TicketTypeIncludedEvent.insert_all!(
            nights.map { |night| { ticket_type_id: pass_tt.id, included_event_id: night.id, created_at: now, updated_at: now } }
          )
          hold = pass_tt.inventory_allocations.create!(
            name: "Hold #{selling_ev.id}-#{idx + 1}", quantity: 2, purpose: "sponsor",
            sponsor_package: pkg, auto_release_at: pkg.claim_deadline_at
          )
          pkg.lines.create!(event_id: selling_ev.id, ticket_type_id: pass_tt.id, inventory_allocation: hold)
          hold
        end
      end
      pkg.update!(state: :open)
      link = Sponsors::ClaimLinkManager.create!(SponsorPackage.find(pkg.id), actor: actor)

      allow(AgeRestrictions::Resolver).to receive(:enforcement_enabled?).and_return(true)

      lookup_result = described_class.lookup(link.raw_token)
      expect(lookup_result.age_requirements.size).to eq(2600)

      claim_ack = {
        confirmed: true,
        scope: lookup_result.age_requirements.map do |entry|
          entry.slice("selling_ticket_type_id", "admission_event_id", "min_age", "rule_version", "disclosure_version")
        end
      }
      slices_ev1 = holds_by_event[0].each_slice(4).to_a
      slices_ev2 = holds_by_event[1].each_slice(4).to_a
      recipients_payload = slices_ev1.zip(slices_ev2).each_with_index.map do |(slice1, slice2), idx|
        recipient("Series Guest #{idx + 1}", "seriesguest#{idx + 1}@test.com",
          *(slice1 + slice2).map { |h| [h, 1] })
      end

      result = described_class.claim(
        raw_token: link.raw_token, idempotency_key: "age-union-multi-selling-over-2500",
        recipients: recipients_payload, lines: [], age_acknowledgement: claim_ack
      )
      expect(result.replayed).to be(false)
      orders = Order.where(source: "sponsor_claim")
      expect(orders.count).to eq(26)
      orders.each do |order|
        expect(order.age_acknowledgement_scope.size).to eq(AgeRestrictions::Acknowledgement::MAX_SCOPE_ENTRIES)
      end

      # Still enforces MAX_SCOPE_ENTRIES (100) per individual (recipient, selling_event) order:
      # Use 2 recipient/event groups so the claim-level aggregate limit is 200 (150 <= 200 passes
      # ClaimService), forcing execution into OrderCreator where the 125-entry order is rejected
      # and both recipients roll back atomically (zero new orders committed).
      valid_second_hold = holds_by_event[1].first
      over_limit_holds = holds_by_event[0].first(5)
      combined_type_ids = ([valid_second_hold] + over_limit_holds).map(&:ticket_type_id)
      combined_scope = claim_ack[:scope].select { |e| combined_type_ids.include?(e["selling_ticket_type_id"]) }
      expect(combined_scope.size).to eq(150)

      expect(Commerce::OrderCreator).to receive(:call).twice.and_call_original
      expect {
        described_class.claim(
          raw_token: link.raw_token, idempotency_key: "age-single-order-over-100",
          recipients: [
            recipient("Under Cap", "undercap@test.com", [valid_second_hold, 1]),
            recipient("Over Cap", "overcap@test.com", *over_limit_holds.map { |h| [h, 1] })
          ],
          lines: [],
          age_acknowledgement: { confirmed: true, scope: combined_scope }
        )
      }.to raise_error(Commerce::OrderCreator::CheckoutError, /maximum number of entries/)
      expect(Order.where(source: "sponsor_claim").count).to eq(26)
    end
  end

  describe "persisted recipient details" do
    it "persists recipient name and email on sponsor-claim orders" do
      hold = hold_for
      link_and_open!(hold)
      link = create_claim_link!

      claim(link.raw_token, recipients: [recipient("Ana", "ana@test.com", [hold, 1])])
      claim_record = SponsorClaim.last
      order = Order.find_by(sponsor_claim_id: claim_record.id)

      expect(order.buyer_name).to eq("Ana")
      expect(order.buyer_email).to eq("ana@test.com")
    end
  end

  describe "#release_or_reject_lease" do
    it "acquires a fresh locked row inside SponsorClaim.transaction for both reject: false and reject: true and guards ownership and zero orders" do
      hold = hold_for(quantity: 5)
      link_and_open!(hold)
      link = create_claim_link!
      owner_a = Digest::SHA256.hexdigest("worker-a")
      owner_b = Digest::SHA256.hexdigest("worker-b")

      service = described_class.new(
        raw_token: link.raw_token,
        idempotency_key: "lease-cleanup-spec",
        recipients: [recipient("Ana", "ana@test.com", [hold, 1])],
        lines: []
      )
      service.instance_variable_set(:@lease_owner_digest, owner_a)

      # 1. reject: false releases lease using a fresh locked re-read inside SponsorClaim.transaction
      claim_release = SponsorClaim.create!(
        sponsor_package: package,
        sponsor_claim_link: link,
        claim_key_digest: described_class.claim_key_digest_for(package, "lease-release-ok"),
        request_digest: Digest::SHA256.hexdigest("release-ok"),
        status: :processing,
        lease_owner_digest: owner_a,
        lease_expires_at: 2.minutes.from_now
      )
      # Dirty the stale in-memory instance to prove the helper re-reads freshly from DB
      claim_release.sponsor_claim_link_id = link.id + 999

      lock_queries = []
      subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
        sql = payload[:sql].to_s
        lock_queries << sql if sql.include?("sponsor_claims") && sql.include?("FOR UPDATE")
      end

      begin
        expect(SponsorClaim).to receive(:transaction).at_least(:once).and_call_original
        service.send(:release_or_reject_lease, claim_release, reject: false)
      ensure
        ActiveSupport::Notifications.unsubscribe(subscriber)
      end

      expect(lock_queries).not_to be_empty
      expect(claim_release.reload).to be_status_processing
      expect(claim_release.lease_owner_digest).to be_nil
      expect(claim_release.lease_expires_at).to be_nil

      # 2. reject: true transitions to :rejected under lock when owned and zero orders
      claim_reject = SponsorClaim.create!(
        sponsor_package: package,
        sponsor_claim_link: link,
        claim_key_digest: described_class.claim_key_digest_for(package, "lease-reject-ok"),
        request_digest: Digest::SHA256.hexdigest("reject-ok"),
        status: :processing,
        lease_owner_digest: owner_a,
        lease_expires_at: 2.minutes.from_now
      )
      service.send(:release_or_reject_lease, claim_reject, reject: true)
      expect(claim_reject.reload).to be_status_rejected
      expect(claim_reject.lease_owner_digest).to be_nil
      expect(claim_reject.lease_expires_at).to be_nil

      # 3. Refuses to reject or release when ownership changed to a successor worker in DB
      claim_stolen = SponsorClaim.create!(
        sponsor_package: package,
        sponsor_claim_link: link,
        claim_key_digest: described_class.claim_key_digest_for(package, "lease-stolen"),
        request_digest: Digest::SHA256.hexdigest("stolen"),
        status: :processing,
        lease_owner_digest: owner_a,
        lease_expires_at: 2.minutes.from_now
      )
      # Another worker took over the lease in DB while `claim_stolen` in memory still holds owner_a
      SponsorClaim.where(id: claim_stolen.id).update_all(
        lease_owner_digest: owner_b,
        lease_expires_at: 2.minutes.from_now
      )

      service.send(:release_or_reject_lease, claim_stolen, reject: true)
      expect(claim_stolen.reload).to be_status_processing
      expect(claim_stolen.lease_owner_digest).to eq(owner_b)

      service.send(:release_or_reject_lease, claim_stolen, reject: false)
      expect(claim_stolen.reload).to be_status_processing
      expect(claim_stolen.lease_owner_digest).to eq(owner_b)

      # 4. Refuses to reject or release when orders already exist on the claim
      claim_with_order = SponsorClaim.create!(
        sponsor_package: package,
        sponsor_claim_link: link,
        claim_key_digest: described_class.claim_key_digest_for(package, "lease-with-order"),
        request_digest: Digest::SHA256.hexdigest("with-order"),
        status: :processing,
        lease_owner_digest: owner_a,
        lease_expires_at: 2.minutes.from_now
      )
      existing_order = create(:order, event: event, source: "sponsor_claim",
        sponsor_claim_id: claim_with_order.id, sponsor_claim_recipient_ordinal: 1)
      expect(claim_with_order.orders.pluck(:id)).to eq([existing_order.id])

      service.send(:release_or_reject_lease, claim_with_order, reject: true)
      expect(claim_with_order.reload).to be_status_processing
      expect(claim_with_order.lease_owner_digest).to eq(owner_a)

      service.send(:release_or_reject_lease, claim_with_order, reject: false)
      expect(claim_with_order.reload).to be_status_processing
      expect(claim_with_order.lease_owner_digest).to eq(owner_a)
    end
  end

  describe "insert savepoint preservation inside an outer joinable transaction" do
    it "rolls back only the insert savepoint on RecordNotUnique for both submit and tombstone lookup and keeps the outer transaction queryable" do
      hold = hold_for(quantity: 5)
      link_and_open!(hold)
      link = create_claim_link!
      key = "savepoint-race-key"

      first_result = claim(link.raw_token, recipients: [recipient("Ana", "ana@test.com", [hold, 1])], key: key)
      expect(first_result.replayed).to be(false)

      # 1. Losing submit writer inside an explicit joinable caller transaction hits real PG unique violation
      ActiveRecord::Base.transaction(joinable: true) do
        first_call = true
        allow(SponsorClaim).to receive(:find_by).and_wrap_original do |original, *args, **kwargs|
          if first_call
            first_call = false
            nil
          else
            original.call(*args, **kwargs)
          end
        end

        replay_result = claim(link.raw_token, recipients: [recipient("Ana", "ana@test.com", [hold, 1])], key: key)
        expect(replay_result.replayed).to be(true)
        expect(replay_result.blind_receipt).to eq(first_result.blind_receipt)

        # Outer caller transaction must still be healthy (not PG::InFailedSqlTransaction)
        expect(SponsorClaim.where(sponsor_package_id: package.id).count).to eq(1)
      end

      # 2. Losing tombstone lookup writer inside an explicit joinable caller transaction hits real PG unique violation
      ActiveRecord::Base.transaction(joinable: true) do
        first_call = true
        allow(SponsorClaim).to receive(:find_by).and_wrap_original do |original, *args, **kwargs|
          if first_call
            first_call = false
            nil
          else
            original.call(*args, **kwargs)
          end
        end

        lookup_result = described_class.lookup(link.raw_token, idempotency_key: key)
        expect(lookup_result.pending_attempt).to eq(
          "status" => "completed",
          "receipt" => first_result.blind_receipt
        )

        # Outer caller transaction must still be healthy (not PG::InFailedSqlTransaction)
        expect(SponsorClaim.where(sponsor_package_id: package.id).count).to eq(1)
      end
    end

    it "rolls back only the issuance savepoint on a later recipient failure inside an outer joinable transaction and releases the lease" do
      hold = hold_for(quantity: 5)
      link_and_open!(hold)
      link = create_claim_link!
      recipients_list = [
        recipient("Ana", "ana@test.com", [hold, 2]),
        recipient("Ben", "ben@test.com", [hold, 1])
      ]

      complete_calls = 0
      allow(Commerce::OrderLifecycle).to receive(:complete!).and_wrap_original do |orig, *args, **kwargs|
        complete_calls += 1
        travel(2.minutes) if complete_calls == 2
        orig.call(*args, **kwargs)
      end

      rescued_error = nil
      ActiveRecord::Base.transaction(joinable: true) do
        begin
          claim(link.raw_token, key: "outer-tx-second-recipient-fail", recipients: recipients_list)
        rescue Commerce::OrderCreator::TransientCheckoutError => e
          rescued_error = e
        end

        # Outer transaction remains healthy and sees zero persisted recipient orders
        expect(Order.where(source: "sponsor_claim").count).to eq(0)
      end

      expect(rescued_error).to be_a(Commerce::OrderCreator::TransientCheckoutError)
      expect(Order.where(source: "sponsor_claim").count).to eq(0)
      expect(Ticket.count).to eq(0)
      expect(hold.reload.issued_quantity).to eq(0)

      claim_record = SponsorClaim.find_by!(
        sponsor_package_id: package.id,
        claim_key_digest: described_class.claim_key_digest_for(package, "outer-tx-second-recipient-fail")
      )
      expect(claim_record).to be_status_processing
      expect(claim_record.lease_owner_digest).to be_nil
      expect(claim_record.lease_expires_at).to be_nil
    end
  end
end

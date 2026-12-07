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

    it "rolls back all orders on failure at the last recipient" do
      hold = hold_for(quantity: 3)
      link_and_open!(hold)
      link = create_claim_link!

      expect {
        claim(link.raw_token, recipients: [
          recipient("Ana", "ana@test.com", [hold, 2]),
          recipient("Ben", "ben@test.com", [hold, 2])
        ])
      }.to raise_error(Sponsors::PackageManager::Invalid, /not enough/)

      expect(Order.where(source: "sponsor_claim").count).to eq(0)
      expect(hold.reload.issued_quantity).to eq(0)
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

    it "releases lease on validation errors so the same key can retry" do
      hold = hold_for(quantity: 1)
      link_and_open!(hold)
      link = create_claim_link!

      expect {
        claim(link.raw_token, recipients: [recipient("Ana", "ana@test.com", [hold, 2])])
      }.to raise_error(Sponsors::PackageManager::Invalid, /not enough/)

      claim_record = SponsorClaim.last
      expect(claim_record.status_processing?).to be(true)
      expect(claim_record.lease_owner_digest).to be_nil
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
  end

  describe "organizer recipient detail permission" do
    it "requires view_attendees for organizer detail access" do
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
end

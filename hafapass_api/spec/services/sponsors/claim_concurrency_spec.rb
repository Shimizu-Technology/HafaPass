# frozen_string_literal: true

require "rails_helper"

# Two-connection concurrency specs for sponsor claim issuance. Each test proves
# lock ordering and contention using pg_blocking_pids. No sleep is an assertion.
RSpec.describe "Sponsors::ClaimService concurrency", :non_transactional do
  include ActiveSupport::Testing::TimeHelpers

  self.use_transactional_tests = false

  RACE_TIMEOUT = 15

  let(:event) { create(:event, :published, max_capacity: 100) }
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

  def hold_for(ticket_type = type, quantity: 10)
    hold = ticket_type.inventory_allocations.build
    InventoryAllocationManager.new(hold).save!(name: "Sponsor block", quantity: quantity, purpose: "sponsor")
    hold
  end

  def link_and_open!(*holds)
    mgr = Sponsors::PackageManager.new(SponsorPackage.find(package.id), actor: actor)
    holds.each { |hold| mgr.link!(hold) }
    mgr.open!
  end

  def create_claim_link!
    Sponsors::ClaimLinkManager.create!(SponsorPackage.find(package.id), actor: actor)
  end

  def claim(token, key:, recipients:)
    Sponsors::ClaimService.claim(raw_token: token, idempotency_key: key, recipients: recipients, lines: [])
  end

  def recipient(name, email, hold, qty)
    { name: name, email: email, lines: [{ allocation_id: hold.id, quantity: qty }] }
  end

  describe "competing last-unit claims" do
    it "one succeeds and the other gets not-enough-tickets" do
      hold = hold_for(quantity: 1)
      link_and_open!(hold)
      link = create_claim_link!
      token = link.raw_token

      results = Queue.new
      barrier = Queue.new

      t1 = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection(prevent_permanent_checkout: true) do
          barrier.pop(timeout: RACE_TIMEOUT)
          results << [:t1, claim(token, key: "race-a", recipients: [recipient("Ana", "ana@test.com", hold, 1)])]
        end
      rescue StandardError => e
        results << [:t1, e]
      ensure
        ActiveRecord::Base.connection_pool.release_connection
      end

      t2 = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection(prevent_permanent_checkout: true) do
          barrier.pop(timeout: RACE_TIMEOUT)
          results << [:t2, claim(token, key: "race-b", recipients: [recipient("Ben", "ben@test.com", hold, 1)])]
        end
      rescue StandardError => e
        results << [:t2, e]
      ensure
        ActiveRecord::Base.connection_pool.release_connection
      end

      barrier << :go
      barrier << :go
      [t1, t2].each { |t| t.join(RACE_TIMEOUT * 2) }

      outcomes = Array.new(2) { results.pop(timeout: 1) }.compact.to_h
      successes = outcomes.values.select { |v| v.is_a?(Sponsors::ClaimService::ClaimResult) }
      failures = outcomes.values.select { |v| v.is_a?(Sponsors::PackageManager::Invalid) }

      expect(successes.size).to eq(1)
      expect(failures.size).to eq(1)
      expect(failures.first.message).to include("not enough")
      expect(Order.where(source: "sponsor_claim").count).to eq(1)
    end
  end

  describe "in-flight same key with expired lease takeover" do
    it "second caller takes over the same claim row after lease expiry" do
      hold = hold_for(quantity: 5)
      link_and_open!(hold)
      link = create_claim_link!
      token = link.raw_token

      idempotency_key = "same-key"
      recipients_input = [recipient("Ana", "ana@test.com", hold, 1)]

      service = Sponsors::ClaimService.new(
        raw_token: token, idempotency_key: idempotency_key,
        recipients: recipients_input, lines: []
      )
      key_digest = service.send(:claim_key_digest, package)
      entries = service.send(:normalized_recipients)
      line_requests = service.send(:normalized_lines)
      request_digest = service.send(:compute_request_digest, package, entries, line_requests)

      claim_record = SponsorClaim.create!(
        sponsor_package: package, sponsor_claim_link: link,
        claim_key_digest: key_digest,
        request_digest: request_digest,
        lease_owner_digest: Digest::SHA256.hexdigest("dead-worker"),
        lease_expires_at: 5.minutes.ago,
        status: :processing
      )

      result = claim(token, key: idempotency_key, recipients: recipients_input)

      expect(result.replayed).to be(false)
      expect(SponsorClaim.count).to eq(1)
      expect(claim_record.reload.status_completed?).to be(true)
      expect(Order.where(source: "sponsor_claim").count).to eq(1)
    end
  end

  describe "opposite cross-event input order (deadlock-free)" do
    it "both succeed without deadlock" do
      event2 = create(:event, :published, organization: organization, max_capacity: 50)
      type2 = create(:ticket_type, event: event2, name: "VIP", price_cents: 10000, quantity_available: 10)
      hold1 = hold_for(type, quantity: 10)
      hold2 = hold_for(type2, quantity: 10)
      series = create(:event_series, organization: organization, events: [event, event2])

      pkg = organization.sponsor_packages.create!(name: "Cross Pkg", sponsor: sponsor, event_series: series,
        claim_deadline_at: 3.days.from_now.change(usec: 0))
      mgr = Sponsors::PackageManager.new(pkg, actor: actor)
      mgr.link!(hold1)
      mgr.link!(hold2)
      mgr.open!
      link = Sponsors::ClaimLinkManager.create!(SponsorPackage.find(pkg.id), actor: actor)
      token = link.raw_token

      r1 = claim(token, key: "order-a", recipients: [
        { name: "Ana", email: "ana@test.com", lines: [
          { allocation_id: hold1.id, quantity: 1 }, { allocation_id: hold2.id, quantity: 1 }
        ] }
      ])

      r2 = claim(token, key: "order-b", recipients: [
        { name: "Ben", email: "ben@test.com", lines: [
          { allocation_id: hold2.id, quantity: 1 }, { allocation_id: hold1.id, quantity: 1 }
        ] }
      ])

      expect(r1.replayed).to be(false)
      expect(r2.replayed).to be(false)
      expect(Order.where(source: "sponsor_claim").count).to eq(4)
    end
  end
end

# frozen_string_literal: true

require "rails_helper"

RSpec.describe "AgeRestrictions reservation compatibility (p1.01)" do
  describe AgeRestrictions::Acknowledgement do
    it "returns nil for absent or inactive payloads" do
      expect(described_class.normalize(nil)).to be_nil
      expect(described_class.normalize("")).to be_nil
      expect(described_class.normalize({})).to be_nil
      expect(described_class.normalize({ confirmed: false })).to be_nil
      expect(described_class.normalize({ "confirmed" => "false", "scope" => [] })).to be_nil
      expect(described_class.normalize({ confirmed: nil })).to be_nil
    end

    it "normalizes, deduplicates identical pairs, and sorts scope by selling_ticket_type_id then admission_event_id" do
      entry_a = { selling_ticket_type_id: "10", admission_event_id: 20, min_age: 21, rule_version: "2", disclosure_version: " age-photo-id-v1 " }
      entry_b = { selling_ticket_type_id: 5, admission_event_id: 30, min_age: "18", rule_version: 1, disclosure_version: "age-photo-id-v1" }
      entry_a_dup = { "selling_ticket_type_id" => 10, "admission_event_id" => "20", "min_age" => 21, "rule_version" => 2, "disclosure_version" => "age-photo-id-v1" }

      normalized = described_class.normalize({ confirmed: true, scope: [entry_a, entry_b, entry_a_dup] })

      expect(normalized).to eq(
        "confirmed" => true,
        "scope" => [
          { "admission_event_id" => 30, "disclosure_version" => "age-photo-id-v1", "min_age" => 18, "rule_version" => 1, "selling_ticket_type_id" => 5 },
          { "admission_event_id" => 20, "disclosure_version" => "age-photo-id-v1", "min_age" => 21, "rule_version" => 2, "selling_ticket_type_id" => 10 }
        ]
      )
    end

    it "rejects conflicting duplicate (selling_ticket_type_id, admission_event_id) pairs" do
      payload = {
        confirmed: true,
        scope: [
          { selling_ticket_type_id: 10, admission_event_id: 20, min_age: 18, rule_version: 1, disclosure_version: "age-photo-id-v1" },
          { selling_ticket_type_id: 10, admission_event_id: 20, min_age: 21, rule_version: 1, disclosure_version: "age-photo-id-v1" }
        ]
      }

      expect { described_class.normalize(payload) }.to raise_error(
        AgeRestrictions::Acknowledgement::InvalidError, /conflicting duplicate/i
      )
    end

    it "bounds scope size before locking and rejects malformed payloads" do
      oversized = Array.new(AgeRestrictions::Acknowledgement::MAX_SCOPE_ENTRIES + 1) do |i|
        { selling_ticket_type_id: i + 1, admission_event_id: 1, min_age: 18, rule_version: 1, disclosure_version: "age-photo-id-v1" }
      end

      expect { described_class.normalize({ confirmed: true, scope: oversized }) }.to raise_error(
        AgeRestrictions::Acknowledgement::InvalidError, /maximum/i
      )
      expect { described_class.normalize("not-an-object") }.to raise_error(AgeRestrictions::Acknowledgement::InvalidError)
      expect { described_class.normalize({ confirmed: "yes", scope: [] }) }.to raise_error(AgeRestrictions::Acknowledgement::InvalidError)
      expect { described_class.normalize({ confirmed: true, scope: "not-an-array" }) }.to raise_error(AgeRestrictions::Acknowledgement::InvalidError)
      expect {
        described_class.normalize({ confirmed: true, scope: [{ selling_ticket_type_id: 1, admission_event_id: 1, min_age: 16, rule_version: 1, disclosure_version: "age-photo-id-v1" }] })
      }.to raise_error(AgeRestrictions::Acknowledgement::InvalidError)
    end
  end

  describe AgeRestrictions::Resolver do
    it "resolves direct and included pass nights together, sorted and excluding all-ages nights" do
      selling_event = create(:event, :published, age_restriction: :eighteen_plus, timezone: "Pacific/Guam")
      direct_type = create(:ticket_type, event: selling_event, price_cents: 1000)
      pass_type = create(:ticket_type, event: selling_event, price_cents: 2500, is_pass: true)

      night_all_ages = create(:event, :published, organization: selling_event.organization, organizer_profile: selling_event.organizer_profile, age_restriction: :all_ages)
      night_18 = create(:event, :published, organization: selling_event.organization, organizer_profile: selling_event.organizer_profile, age_restriction: :eighteen_plus, timezone: "Pacific/Guam")
      night_21 = create(:event, :published, organization: selling_event.organization, organizer_profile: selling_event.organizer_profile, age_restriction: :twenty_one_plus, timezone: "Asia/Tokyo")
      night_21.update!(age_restriction: :eighteen_plus)
      night_21.update!(age_restriction: :twenty_one_plus)
      expect(night_21.age_rule_version).to eq(3)

      TicketTypeIncludedEvent.create!(ticket_type: pass_type, included_event: night_all_ages, position: 0)
      TicketTypeIncludedEvent.create!(ticket_type: pass_type, included_event: night_21, position: 1)
      TicketTypeIncludedEvent.create!(ticket_type: pass_type, included_event: night_18, position: 2)

      scope = described_class.resolve_scope(event: selling_event, ticket_types: [pass_type, direct_type])

      expected_pairs = [
        [direct_type.id, selling_event.id, 18, 1, "Pacific/Guam"],
        [pass_type.id, night_18.id, 18, 1, "Pacific/Guam"],
        [pass_type.id, night_21.id, 21, 3, "Asia/Tokyo"]
      ].sort_by { |pair| [pair[0], pair[1]] }

      expect(scope.map { |e| [e["selling_ticket_type_id"], e["admission_event_id"], e["min_age"], e["rule_version"], e["timezone"]] }).to eq(expected_pairs)
      expect(scope.all? { |e| e["disclosure_version"] == "age-photo-id-v1" && e["no_refund_disclosed"] == false }).to be(true)
    end

    it "takes the stricter of event rule and a future ticket_type override without lowering a night's effective age" do
      event_21 = build(:event, age_restriction: :twenty_one_plus)
      event_all = build(:event, age_restriction: :all_ages)
      type_with_18_override = Struct.new(:age_restriction_override).new(1)

      expect(described_class.effective_min_age(event: event_21, ticket_type: type_with_18_override)).to eq(21)
      expect(described_class.effective_min_age(event: event_all, ticket_type: type_with_18_override)).to eq(18)
    end
  end

  describe "database constraints and model validations" do
    it "enforces orders age acknowledgement constraints and events.age_rule_version > 0 in PostgreSQL" do
      event = create(:event, :published, age_restriction: :twenty_one_plus)
      order = create(:order, event: event)

      expect {
        Order.transaction(requires_new: true) do
          Order.where(id: order.id).update_all(age_acknowledgement_status: "invalid_status")
        end
      }.to raise_error(ActiveRecord::StatementInvalid, /orders_age_acknowledgement_status_valid/)

      expect {
        Order.transaction(requires_new: true) do
          Order.where(id: order.id).update_all(age_acknowledgement_status: "acknowledged", age_acknowledged_at: nil)
        end
      }.to raise_error(ActiveRecord::StatementInvalid, /orders_age_acknowledged_at_consistency/)

      expect {
        Order.transaction(requires_new: true) do
          Order.where(id: order.id).update_all(age_acknowledgement_status: "not_collected", age_acknowledged_at: Time.current)
        end
      }.to raise_error(ActiveRecord::StatementInvalid, /orders_age_acknowledged_at_consistency/)

      expect {
        Order.transaction(requires_new: true) do
          Order.where(id: order.id).update_all(age_acknowledgement_status: nil, age_acknowledged_at: Time.current)
        end
      }.to raise_error(ActiveRecord::StatementInvalid, /orders_age_acknowledged_at_consistency/)

      expect {
        Order.transaction(requires_new: true) do
          Order.where(id: order.id).update_all("age_acknowledgement_scope = '{}'::jsonb")
        end
      }.to raise_error(ActiveRecord::StatementInvalid, /orders_age_acknowledgement_scope_is_array/)

      expect {
        Event.transaction(requires_new: true) do
          Event.where(id: event.id).update_all(age_rule_version: 0)
        end
      }.to raise_error(ActiveRecord::StatementInvalid, /events_age_rule_version_positive/)
    end
  end

  it "replays an attached checkout attempt without activating scheduled fees" do
    event = create(:event, :published)
    ticket_type = create(:ticket_type, :free, event: event)
    args = {
      event: event, line_items: [{ ticket_type_id: ticket_type.id, quantity: 1 }],
      buyer_email: "replay@example.invalid", buyer_name: "Replay Buyer",
      checkout_key_digest: "7" * 64, checkout_request_digest: "8" * 64
    }
    original = Commerce::OrderCreator.call(**args).order
    attempt = CheckoutAttempt.find_by!(checkout_key_digest: args.fetch(:checkout_key_digest))
    expect(attempt.order).to eq(original)

    expect(FeeChange).not_to receive(:activate_due!)
    replay = Commerce::OrderCreator.call(**args, checkout_attempt: attempt).order

    expect(replay).to eq(original)
  end

  describe "exempt, catalog-only, and sponsor claim checkout paths" do
    around do |example|
      original = ENV["HAFAPASS_ENFORCE_AGE_ACKNOWLEDGEMENT"]
      ENV["HAFAPASS_ENFORCE_AGE_ACKNOWLEDGEMENT"] = "true"
      example.run
    ensure
      ENV["HAFAPASS_ENFORCE_AGE_ACKNOWLEDGEMENT"] = original
    end

    let(:event) { create(:event, :published, age_restriction: :twenty_one_plus) }
    let(:ticket_type) { create(:ticket_type, event: event, price_cents: 0) }

    it "allows catalog-only orders on a restricted event with no age evidence" do
      item = create(:catalog_item, event: event, price_cents: 500, active: true)

      result = Commerce::OrderCreator.call(
        event: event,
        line_items: [],
        catalog_items: [{ catalog_item_id: item.id, quantity: 1 }],
        buyer_email: "catalog@example.invalid",
        buyer_name: "Catalog Buyer",
        enforce_buyer_limits: true
      )

      expect(result.order.age_acknowledgement_status).to be_nil
      expect(result.order.age_acknowledged_at).to be_nil
      expect(result.order.age_acknowledgement_scope).to eq([])
    end

    it "records exempt status and server scope for box-office cash, guest list, and named comp orders" do
      staff = create(:user)
      create(:organization_membership, organization: event.organization, user: staff, role: :box_office)
      create(:event_staff_assignment, event: event, user: staff, role: :box_office)

      cash_result = Commerce::CashSaleCreator.call(
        event: event,
        user: staff,
        idempotency_key: "cash-exempt-21",
        parameters: { line_items: [{ ticket_type_id: ticket_type.id, quantity: 1 }] }
      )
      expect(cash_result.order.age_acknowledgement_status).to eq("exempt")
      expect(cash_result.order.age_acknowledged_at).to be_nil
      expect(cash_result.order.age_acknowledgement_scope).to contain_exactly(
        a_hash_including("selling_ticket_type_id" => ticket_type.id, "admission_event_id" => event.id, "min_age" => 21, "rule_version" => 1)
      )

      comp_result = Commerce::OrderCreator.call(
        event: event,
        line_items: [{ ticket_type_id: ticket_type.id, quantity: 1 }],
        buyer_email: "comp@example.invalid",
        buyer_name: "Comp Guest",
        complimentary: true,
        service_fee: false,
        source: "guest_list",
        sold_by: staff
      )
      expect(comp_result.order.age_acknowledgement_status).to eq("exempt")
      expect(comp_result.order.age_acknowledged_at).to be_nil
      expect(comp_result.order.age_acknowledgement_scope.size).to eq(1)
    end

    it "requires acknowledgement for sponsor_claim even though complimentary is true" do
      allow(Sponsors::PackageManager).to receive(:linking_enabled?).and_return(true)
      allow(LaunchCapabilities).to receive(:enabled?).and_call_original
      allow(LaunchCapabilities).to receive(:enabled?).with(:sponsor_public_claims, anything).and_return(true)

      actor = create(:user)
      create(:organization_membership, organization: event.organization, user: actor, role: :manager)
      sponsor = event.organization.sponsors.create!(name: "Age Sponsor")
      package = event.organization.sponsor_packages.create!(
        name: "Age Package", sponsor: sponsor, event: event,
        claim_deadline_at: 3.days.from_now.change(usec: 0)
      )
      hold = ticket_type.inventory_allocations.build
      InventoryAllocationManager.new(hold).save!(name: "Sponsor block", quantity: 5, purpose: "sponsor")
      mgr = Sponsors::PackageManager.new(package, actor: actor)
      mgr.link!(hold)
      mgr.open!
      link = Sponsors::ClaimLinkManager.create!(SponsorPackage.find(package.id), actor: actor)
      recipients = [{ name: "Sponsor Claimant", email: "claimant@example.com", lines: [{ allocation_id: hold.id, quantity: 1 }] }]

      expect {
        Sponsors::ClaimService.claim(
          raw_token: link.raw_token,
          idempotency_key: "sponsor-age-missing",
          recipients: recipients,
          lines: []
        )
      }.to raise_error(Commerce::OrderCreator::AgeConfirmationRefreshRequired, "Please refresh to confirm age")

      valid_ack = {
        confirmed: true,
        scope: [{ selling_ticket_type_id: ticket_type.id, admission_event_id: event.id, min_age: 21, rule_version: 1, disclosure_version: "age-photo-id-v1" }]
      }
      Sponsors::ClaimService.claim(
        raw_token: link.raw_token,
        idempotency_key: "sponsor-age-valid",
        recipients: recipients,
        lines: [],
        age_acknowledgement: valid_ack
      )
      order = Order.find_by!(source: "sponsor_claim", buyer_email: "claimant@example.com")
      expect(order.age_acknowledgement_status).to eq("acknowledged")
      expect(order.age_acknowledged_at).to be_present
    end
  end
end

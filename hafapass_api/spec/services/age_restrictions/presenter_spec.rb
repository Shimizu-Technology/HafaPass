# frozen_string_literal: true

require "rails_helper"

RSpec.describe AgeRestrictions::Presenter do
  include ActiveSupport::Testing::TimeHelpers

  let(:baseline_register) { YAML.safe_load_file(PolicyRegistry::DOCUMENT_PATH) }
  let(:organization) { create(:organization) }
  let(:other_organization) { create(:organization) }

  around do |example|
    keys = %w[
      HAFAPASS_LAUNCH_SCOPE
      HAFAPASS_ALLOWLIST_AGE_NO_REFUND_DISCLOSURE
      HAFAPASS_POLICY_REVISION_AGE_NO_REFUND_DISCLOSURE
    ]
    original = ENV.to_h.slice(*keys)
    keys.each { |key| ENV.delete(key) }
    example.run
  ensure
    keys.each { |key| ENV[key] = original[key] }
  end

  def approve_register
    PlatformCapabilityReviews::Manager.quick_approve!(capability: "policy_register", actor: create(:user, :admin))
  end

  describe "policy-backed disclosure resolution" do
    let(:event) { create(:event, :published, organization: organization, age_restriction: :twenty_one_plus, timezone: "Pacific/Guam") }
    let!(:ticket_type) { create(:ticket_type, event: event, name: "VIP Entry") }

    it "uses baseline age-photo-id-v1 when policy switches are off" do
      result = described_class.for_event(event, ticket_types: [ticket_type])

      expect(result[:disclosure_version]).to eq("age-photo-id-v1")
      expect(result[:no_refund_disclosed]).to be(false)
      expect(result.dig(:copy, :no_refund_notice)).to be_nil
      expect(result.dig(:copy, :checkbox_label_21)).not_to include("non-refundable")
      expect(result.dig(:event_rule, :badge)).to eq("21+ · photo ID required")
      expect(result[:entries]).to contain_exactly(
        include(
          selling_ticket_type_id: ticket_type.id,
          selling_ticket_type_name: "VIP Entry",
          admission_event_id: event.id,
          min_age: 21,
          rule_version: 1,
          timezone: "Pacific/Guam",
          disclosure_version: "age-photo-id-v1",
          no_refund_disclosed: false,
          badge: "21+ · photo ID required"
        )
      )
    end

    it "enables no-refund disclosure only for an allowlisted test organization" do
      ENV["HAFAPASS_ALLOWLIST_AGE_NO_REFUND_DISCLOSURE"] = organization.id.to_s
      other_event = create(:event, :published, organization: other_organization, age_restriction: :eighteen_plus)
      other_type = create(:ticket_type, event: other_event, name: "GA")

      allowlisted = described_class.for_event(event, ticket_types: [ticket_type])
      unallowlisted = described_class.for_event(other_event, ticket_types: [other_type])

      expect(allowlisted[:disclosure_version]).to eq("age-no-refund-v1")
      expect(allowlisted[:no_refund_disclosed]).to be(true)
      expect(allowlisted.dig(:copy, :no_refund_notice)).to include("non-refundable")
      expect(allowlisted.dig(:copy, :checkbox_label_21)).to include("non-refundable")
      expect(allowlisted[:entries].first).to include(
        disclosure_version: "age-no-refund-v1",
        no_refund_disclosed: true
      )

      expect(unallowlisted[:disclosure_version]).to eq("age-photo-id-v1")
      expect(unallowlisted[:no_refund_disclosed]).to be(false)
      expect(unallowlisted.dig(:copy, :no_refund_notice)).to be_nil
      expect(unallowlisted[:entries].first).to include(
        min_age: 18,
        badge: "18+ · photo ID required",
        disclosure_version: "age-photo-id-v1",
        no_refund_disclosed: false
      )
    end

    it "uses the approved configured switch revision and reverts immediately on approval expiry or revocation" do
      promoted = baseline_register.merge(
        "version" => "2026-12-batch2",
        "policy_switch_revisions" => { "age_no_refund_disclosure" => "batch2-r1" }
      )
      allow(PolicyRegistry).to receive(:registry).and_return(promoted)
      ENV["HAFAPASS_POLICY_REVISION_AGE_NO_REFUND_DISCLOSURE"] = "batch2-r1"

      # Before approval: stays baseline.
      before_approval = described_class.for_event(event, ticket_types: [ticket_type])
      expect(before_approval[:disclosure_version]).to eq("age-photo-id-v1")
      expect(before_approval[:no_refund_disclosed]).to be(false)

      # With active approval: uses configured switch revision.
      approval = approve_register
      active = described_class.for_event(event, ticket_types: [ticket_type])
      expect(active[:disclosure_version]).to eq("age-no-refund-batch2-r1")
      expect(active[:no_refund_disclosed]).to be(true)
      expect(active.dig(:copy, :no_refund_notice)).to include("non-refundable")

      # When approval expires: reverts to baseline.
      travel_to(approval.expires_at, with_usec: true) do
        expired = described_class.for_event(event, ticket_types: [ticket_type])
        expect(expired[:disclosure_version]).to eq("age-photo-id-v1")
        expect(expired[:no_refund_disclosed]).to be(false)
      end

      # When approval is revoked: reverts to baseline.
      PlatformCapabilityReviews::Manager.revoke!(approval: approval, actor: approval.actor_user, reason: "Test revocation")
      revoked = described_class.for_event(event, ticket_types: [ticket_type])
      expect(revoked[:disclosure_version]).to eq("age-photo-id-v1")
      expect(revoked[:no_refund_disclosed]).to be(false)
    end

    it "fails closed to baseline when policy revision is unknown or draft even for an allowlisted org" do
      ENV["HAFAPASS_ALLOWLIST_AGE_NO_REFUND_DISCLOSURE"] = organization.id.to_s
      ENV["HAFAPASS_POLICY_REVISION_AGE_NO_REFUND_DISCLOSURE"] = "unapproved-rev"

      result = described_class.for_event(event, ticket_types: [ticket_type])
      expect(result[:disclosure_version]).to eq("age-photo-id-v1")
      expect(result[:no_refund_disclosed]).to be(false)
    end
  end

  describe "mixed-night pass and older/exempt order presentation" do
    let(:pass_event) { create(:event, :published, organization: organization, age_restriction: :all_ages, title: "Weekend Festival Pass") }
    let(:night_one) { create(:event, :published, organization: organization, age_restriction: :all_ages, title: "Night 1: Family Opening", starts_at: 2.days.from_now) }
    let(:night_two) { create(:event, :published, organization: organization, age_restriction: :eighteen_plus, title: "Night 2: Late Showcase", starts_at: 3.days.from_now) }
    let(:night_three) { create(:event, :published, organization: organization, age_restriction: :twenty_one_plus, title: "Night 3: Afterparty", starts_at: 4.days.from_now) }
    let!(:pass_type) do
      create(:ticket_type, event: pass_event, name: "3-Night All Access", is_pass: true, admissions_per_night: 2).tap do |tt|
        TicketTypeIncludedEvent.create!(ticket_type: tt, included_event: night_one, position: 0)
        TicketTypeIncludedEvent.create!(ticket_type: tt, included_event: night_two, position: 1)
        TicketTypeIncludedEvent.create!(ticket_type: tt, included_event: night_three, position: 2)
      end
    end

    it "names only restricted pass nights truthfully and deduplicates family-pass children" do
      tt_disclosure = described_class.for_ticket_type(event: pass_event, ticket_type: pass_type)

      expect(tt_disclosure).to include(
        is_pass: true,
        total_nights_count: 3,
        restricted_nights_count: 2,
        all_nights_restricted: false,
        summary_badge: nil
      )
      expect(tt_disclosure[:entries].map { |e| [e[:admission_event_id], e[:min_age], e[:badge]] }).to eq([
        [night_two.id, 18, "18+ · photo ID required"],
        [night_three.id, 21, "21+ · photo ID required"]
      ])
      expect(described_class.for_pass_night(included_event: night_one, ticket_type: pass_type)).to be_nil
      expect(described_class.for_pass_night(included_event: night_three, ticket_type: pass_type)).to include(
        min_age: 21,
        badge: "21+ · photo ID required"
      )

      order = create(:order, event: pass_event, age_acknowledgement_status: nil, age_acknowledgement_scope: [])
      parent = create(:ticket, order: order, event: pass_event, ticket_type: pass_type)
      2.times do |i|
        create(:ticket, order: order, event: night_one, ticket_type: pass_type, parent_ticket: parent, pass_admission_number: i + 1)
        create(:ticket, order: order, event: night_two, ticket_type: pass_type, parent_ticket: parent, pass_admission_number: i + 1)
        create(:ticket, order: order, event: night_three, ticket_type: pass_type, parent_ticket: parent, pass_admission_number: i + 1)
      end

      parent_disclosure = described_class.for_pass_parent(parent)
      expect(parent_disclosure[:entries].size).to eq(2)
      expect(parent_disclosure[:summary_badge]).to be_nil

      # Older order (nil status, empty stored scope) still renders restricted nights truthfully without no-refund text.
      order_disclosure = described_class.for_order(order)
      expect(order_disclosure[:acknowledgement_status]).to be_nil
      expect(order_disclosure[:no_refund_disclosed]).to be(false)
      expect(order_disclosure[:no_refund_notice]).to be_nil
      expect(order_disclosure[:entries].map { |e| e[:admission_event_title] }).to eq([
        "Night 2: Late Showcase",
        "Night 3: Afterparty"
      ])
    end

    it "never shows no-refund wording on exempt comp/guest orders even when the org switch is enabled" do
      ENV["HAFAPASS_ALLOWLIST_AGE_NO_REFUND_DISCLOSURE"] = organization.id.to_s
      order = create(
        :order,
        event: night_three,
        age_acknowledgement_status: "exempt",
        age_acknowledgement_scope: [
          {
            "selling_ticket_type_id" => pass_type.id,
            "admission_event_id" => night_three.id,
            "min_age" => 21,
            "rule_version" => 1,
            "disclosure_version" => "age-no-refund-v1",
            "timezone" => night_three.timezone,
            "no_refund_disclosed" => true
          }
        ]
      )
      ga = create(:ticket_type, event: night_three, name: "Comp VIP")
      create(:ticket, order: order, event: night_three, ticket_type: ga)

      order_disclosure = described_class.for_order(order)
      expect(order_disclosure[:acknowledgement_status]).to eq("exempt")
      expect(order_disclosure[:no_refund_disclosed]).to be(false)
      expect(order_disclosure[:no_refund_notice]).to be_nil
      expect(order_disclosure[:entries].first[:badge]).to eq("21+ · photo ID required")
    end

    it "returns nil for catalog-only orders on restricted events" do
      item = create(:catalog_item, event: night_three, price_cents: 1000, active: true)
      order = create(:order, event: night_three)
      create(:order_item, order: order, ticket_type: nil, catalog_item: item, item_kind: :donation, name: item.name, quantity: 1, unit_price_cents: 1000, subtotal_cents: 1000)

      expect(described_class.for_order(order)).to be_nil
    end
  end
end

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

  describe "read-only policy approval evaluation under commerce locks" do
    let(:event) { create(:event, :published, organization: organization, age_restriction: :twenty_one_plus, timezone: "Pacific/Guam") }
    let!(:ticket_type) { create(:ticket_type, event: event, name: "Door GA") }

    it "evaluates global policy approval without invoking SiteSetting.instance or FeeChange.activate_due! while preserving exact digest inputs" do
      SiteSetting.instance
      promoted = baseline_register.merge(
        "version" => "2026-12-batch2",
        "policy_switch_revisions" => { "age_no_refund_disclosure" => "batch2-r1" }
      )
      allow(PolicyRegistry).to receive(:registry).and_return(promoted)
      ENV["HAFAPASS_POLICY_REVISION_AGE_NO_REFUND_DISCLOSURE"] = "batch2-r1"

      approval = approve_register
      expect(PolicyRegistry.registry_digest(read_only: true)).to eq(PolicyRegistry.registry_digest(read_only: false))

      expect(SiteSetting).not_to receive(:instance)
      expect(FeeChange).not_to receive(:activate_due!)

      scope = AgeRestrictions::Resolver.resolve_scope(event: event, ticket_types: [ticket_type])
      expect(scope.sole).to include(
        "disclosure_version" => "age-no-refund-batch2-r1",
        "no_refund_disclosed" => true
      )

      cache_state = AgeRestrictions::Resolver.public_cache_state
      expect(cache_state[:key]).to include("batch2-r1", approval.id)
      expect(cache_state[:expires_at]).to be_within(1.second).of(approval.expires_at)
    end

    it "matches PolicyRegistry digest inputs even when no SiteSetting row exists yet without inserting a row" do
      SiteSetting.delete_all
      expect {
        terms = PolicyRegistry.material_terms(read_only: true)
        expect(terms).to include(
          "service_fee_percent" => SiteSetting::DEFAULT_SERVICE_FEE_PERCENT.to_d.to_s,
          "service_fee_flat_cents" => SiteSetting::DEFAULT_SERVICE_FEE_FLAT_CENTS,
          "processing_fee_bearer" => "platform",
          "payout_schedule_text" => SiteSetting::DEFAULT_PAYOUT_SCHEDULE_TEXT
        )
      }.not_to change(SiteSetting, :count)
    end
  end

  describe "order/ticket evidence matching, changed rules, transfers, revoked policy, and historical evidence" do
    let(:pass_event) { create(:event, :published, organization: organization, age_restriction: :all_ages, title: "Island Pass") }
    let(:night_one) { create(:event, :published, organization: organization, age_restriction: :all_ages, title: "Night 1: Open", starts_at: 2.days.from_now) }
    let(:night_two) { create(:event, :published, organization: organization, age_restriction: :eighteen_plus, title: "Night 2: Club", starts_at: 3.days.from_now) }
    let(:night_three) { create(:event, :published, organization: organization, age_restriction: :twenty_one_plus, title: "Night 3: Lounge", starts_at: 4.days.from_now) }
    let!(:pass_type) do
      create(:ticket_type, event: pass_event, name: "3-Night Pass", is_pass: true).tap do |tt|
        TicketTypeIncludedEvent.create!(ticket_type: tt, included_event: night_one, position: 0)
        TicketTypeIncludedEvent.create!(ticket_type: tt, included_event: night_two, position: 1)
        TicketTypeIncludedEvent.create!(ticket_type: tt, included_event: night_three, position: 2)
      end
    end

    def create_pass_order(status:, acknowledged_at:, scope:)
      order = create(
        :order,
        event: pass_event,
        age_acknowledgement_status: status,
        age_acknowledged_at: acknowledged_at,
        age_acknowledgement_scope: scope
      )
      parent = create(:ticket, order: order, event: pass_event, ticket_type: pass_type)
      c1 = create(:ticket, order: order, event: night_one, ticket_type: pass_type, parent_ticket: parent)
      c2 = create(:ticket, order: order, event: night_two, ticket_type: pass_type, parent_ticket: parent)
      c3 = create(:ticket, order: order, event: night_three, ticket_type: pass_type, parent_ticket: parent)
      [order, parent, c1, c2, c3]
    end

    it "shows blanket no-refund only when every current restricted pair matches recorded age, rule version, and active policy" do
      ENV["HAFAPASS_ALLOWLIST_AGE_NO_REFUND_DISCLOSURE"] = organization.id.to_s
      recorded_scope = AgeRestrictions::Resolver.resolve_scope(event: pass_event, ticket_types: [pass_type])
      order, _parent, _c1, c2, _c3 = create_pass_order(
        status: "acknowledged",
        acknowledged_at: Time.current,
        scope: recorded_scope
      )

      # Both restricted nights match recorded evidence -> consistent no-refund disclosure.
      matched = described_class.for_order(order)
      expect(matched[:no_refund_disclosed]).to be(true)
      expect(matched[:disclosure_version]).to eq("age-no-refund-v1")
      expect(matched[:no_refund_notice]).to eq(described_class::NO_REFUND_NOTICE)
      expect(matched[:entries].map { |e| [e[:admission_event_id], e[:no_refund_disclosed]] }).to eq([
        [night_two.id, true],
        [night_three.id, true]
      ])

      # Night 1 becomes newly restricted -> must NOT imply all current restricted nights are non-refundable,
      # keeps still-matching Night 2/3 no-refund terms scoped to those pairs, and keeps historical evidence visible.
      night_one.update!(age_restriction: :eighteen_plus)
      newly_restricted = described_class.for_order(order.reload)
      expect(newly_restricted[:entries].map { |e| e[:admission_event_id] }).to eq([night_one.id, night_two.id, night_three.id])
      expect(newly_restricted[:no_refund_disclosed]).to be(false)
      expect(newly_restricted[:no_refund_notice]).to be_nil
      expect(newly_restricted[:disclosure_version]).to eq("age-photo-id-v1")
      expect(newly_restricted[:photo_id_notice]).to eq(described_class::PHOTO_ID_NOTICE)
      expect(newly_restricted[:recorded_scope]).to eq(recorded_scope)
      expect(newly_restricted[:show_historical_acknowledgement]).to be(true)
      expect(newly_restricted[:entries].find { |e| e[:admission_event_id] == night_one.id }).to include(
        no_refund_disclosed: false,
        no_refund_notice: nil
      )
      expect(newly_restricted[:entries].find { |e| e[:admission_event_id] == night_two.id }).to include(
        no_refund_disclosed: true,
        no_refund_notice: described_class::NO_REFUND_NOTICE
      )
      newly_lines = described_class.plain_lines_for_order(newly_restricted)
      expect(newly_lines.join("\n")).to include("Age disclosure recorded at purchase:")
      night_one_idx = newly_lines.index { |line| line.include?("Night 1: Open") }
      expect(newly_lines[night_one_idx + 1]).not_to include("non-refundable")

      # Reset Night 1 back to all_ages, then tighten Night 2 from 18+ v1 -> 21+ v2.
      night_one.update!(age_restriction: :all_ages)
      night_two.update!(age_restriction: :twenty_one_plus)
      tightened = described_class.for_order(order.reload)
      expect(tightened[:no_refund_disclosed]).to be(false)
      expect(tightened[:no_refund_notice]).to be_nil
      expect(tightened[:disclosure_version]).to eq("age-photo-id-v1")
      expect(tightened[:show_historical_acknowledgement]).to be(true)
      expect(tightened[:entries].find { |e| e[:admission_event_id] == night_two.id }).to include(
        min_age: 21,
        rule_version: 2,
        badge: "21+ · photo ID required",
        no_refund_disclosed: false,
        no_refund_notice: nil,
        disclosure_version: "age-photo-id-v1"
      )
      expect(tightened[:entries].find { |e| e[:admission_event_id] == night_three.id }).to include(
        min_age: 21,
        rule_version: 1,
        no_refund_disclosed: true,
        no_refund_notice: described_class::NO_REFUND_NOTICE,
        disclosure_version: "age-no-refund-v1"
      )
      expect(described_class.for_ticket(c2.reload)).to include(
        min_age: 21,
        no_refund_disclosed: false,
        no_refund_notice: nil,
        disclosure_version: "age-photo-id-v1"
      )
      tightened_presentation = described_class.order_presentation(tightened)
      expect(tightened_presentation.dig(:current, :no_refund_notice)).to be_nil
      expect(tightened_presentation.dig(:current, :entries).find { |e| e[:label].include?("Night 2: Club") }[:no_refund_notice]).to be_nil
      expect(tightened_presentation.dig(:current, :entries).find { |e| e[:label].include?("Night 3: Lounge") }[:no_refund_notice]).to eq(described_class::NO_REFUND_NOTICE)
      expect(tightened_presentation.dig(:historical, :heading)).to eq("Age disclosure recorded at purchase")

      # Relax Night 2 to all_ages while Night 3 stays 21+ matching -> historical evidence remains visible alongside Night 3.
      night_two.update!(age_restriction: :all_ages)
      one_disappeared = described_class.for_order(order.reload)
      expect(one_disappeared[:entries].map { |e| e[:admission_event_id] }).to eq([night_three.id])
      expect(one_disappeared[:no_refund_disclosed]).to be(true)
      expect(one_disappeared[:show_historical_acknowledgement]).to be(true)
      disappeared_lines = described_class.plain_lines_for_order(one_disappeared).join("\n")
      expect(disappeared_lines).to include("Night 3: Lounge (21+ · photo ID required)")
      expect(disappeared_lines).to include("Age disclosure recorded at purchase:")
      expect(disappeared_lines).to include("Night 2: Club (18+ · v1 · age-no-refund-v1)")
    end

    it "shows current photo-ID rule without blanket no-refund for not_collected, transferred, and revoked-policy orders" do
      promoted = baseline_register.merge(
        "version" => "2026-12-batch2",
        "policy_switch_revisions" => { "age_no_refund_disclosure" => "batch2-r1" }
      )
      allow(PolicyRegistry).to receive(:registry).and_return(promoted)
      ENV["HAFAPASS_POLICY_REVISION_AGE_NO_REFUND_DISCLOSURE"] = "batch2-r1"
      approval = approve_register

      recorded_scope = AgeRestrictions::Resolver.resolve_scope(event: pass_event, ticket_types: [pass_type])
      ack_order, _parent, _c1, c2, _c3 = create_pass_order(
        status: "acknowledged",
        acknowledged_at: Time.current,
        scope: recorded_scope
      )
      not_collected_order, = create_pass_order(
        status: "not_collected",
        acknowledged_at: nil,
        scope: recorded_scope
      )

      # not_collected never claims no-refund even with active policy.
      nc = described_class.for_order(not_collected_order)
      expect(nc[:no_refund_disclosed]).to be(false)
      expect(nc[:no_refund_notice]).to be_nil
      expect(nc[:disclosure_version]).to eq("age-photo-id-v1")
      expect(nc[:historical_acknowledgement]).to be_nil

      # Transferred ticket shows truthful photo-ID rule without no-refund claim to recipient;
      # former buyer's order view excludes transferred Night 2 from current rules, keeps Night 3, and shows purchase history.
      recipient = create(:user)
      c2.update!(holder_user: recipient, holder_email: recipient.email)
      expect(described_class.for_ticket(c2.reload)).to include(
        badge: "18+ · photo ID required",
        no_refund_disclosed: false,
        no_refund_notice: nil,
        disclosure_version: "age-photo-id-v1"
      )
      transferred_order_view = described_class.for_order(ack_order.reload)
      expect(transferred_order_view[:entries].map { |e| e[:admission_event_id] }).to eq([night_three.id])
      expect(transferred_order_view[:no_refund_disclosed]).to be(true)
      expect(transferred_order_view[:show_historical_acknowledgement]).to be(true)
      expect(transferred_order_view.dig(:historical_acknowledgement, :entries).map { |e| e[:admission_event_id] })
        .to contain_exactly(night_two.id, night_three.id)

      # Restore holder, then revoke policy approval -> zero current no-refund claims, historical evidence stays visible & immutable.
      c2.update!(holder_user: nil, holder_email: ack_order.buyer_email)
      PlatformCapabilityReviews::Manager.revoke!(approval: approval, actor: approval.actor_user, reason: "Revoked")
      revoked_view = described_class.for_order(ack_order.reload)
      expect(revoked_view[:no_refund_disclosed]).to be(false)
      expect(revoked_view[:no_refund_notice]).to be_nil
      expect(revoked_view[:disclosure_version]).to eq("age-photo-id-v1")
      expect(revoked_view[:photo_id_notice]).to eq(described_class::PHOTO_ID_NOTICE)
      expect(revoked_view[:recorded_scope]).to eq(recorded_scope)
      expect(revoked_view[:show_historical_acknowledgement]).to be(true)
      expect(revoked_view[:entries]).to all(include(no_refund_disclosed: false, no_refund_notice: nil))
      revoked_presentation = described_class.order_presentation(revoked_view)
      expect(revoked_presentation.dig(:current, :no_refund_notice)).to be_nil
      expect(revoked_presentation.dig(:current, :entries).map { |e| e[:no_refund_notice] }).to all(be_nil)
      expect(revoked_presentation.dig(:historical, :heading)).to eq("Age disclosure recorded at purchase")
      expect(revoked_presentation.dig(:historical, :note)).to include("Recorded at purchase for the listed item(s):")
    end

    it "preserves explicitly historical recorded evidence when live restrictions disappear without synthesizing missing terms" do
      ENV["HAFAPASS_ALLOWLIST_AGE_NO_REFUND_DISCLOSURE"] = organization.id.to_s
      nr_scope = AgeRestrictions::Resolver.resolve_scope(event: pass_event, ticket_types: [pass_type])
      nr_order, = create_pass_order(status: "acknowledged", acknowledged_at: Time.current, scope: nr_scope)

      ENV.delete("HAFAPASS_ALLOWLIST_AGE_NO_REFUND_DISCLOSURE")
      baseline_scope = AgeRestrictions::Resolver.resolve_scope(event: pass_event, ticket_types: [pass_type])
      baseline_order, = create_pass_order(status: "acknowledged", acknowledged_at: Time.current, scope: baseline_scope)

      # Both restricted nights relax to all_ages.
      night_two.update!(age_restriction: :all_ages)
      night_three.update!(age_restriction: :all_ages)

      nr_relaxed = described_class.for_order(nr_order.reload)
      expect(nr_relaxed[:entries]).to be_empty
      expect(nr_relaxed[:no_refund_disclosed]).to be(false)
      expect(nr_relaxed[:no_refund_notice]).to be_nil
      expect(nr_relaxed[:photo_id_notice]).to be_nil
      expect(nr_relaxed[:disclosure_version]).to be_nil
      expect(nr_relaxed[:historical_acknowledgement]).to include(
        no_refund_disclosed: true,
        no_refund_notice: described_class::NO_REFUND_NOTICE
      )
      nr_lines = described_class.plain_lines_for_order(nr_relaxed).join("\n")
      expect(nr_lines).to include("Age disclosure recorded at purchase:")
      expect(nr_lines).to include("Recorded at purchase for the listed item(s):")
      expect(nr_lines).not_to include("Age requirement & photo ID:")

      baseline_relaxed = described_class.for_order(baseline_order.reload)
      expect(baseline_relaxed[:entries]).to be_empty
      expect(baseline_relaxed[:historical_acknowledgement]).to include(
        no_refund_disclosed: false,
        no_refund_notice: nil
      )
      baseline_lines = described_class.plain_lines_for_order(baseline_relaxed).join("\n")
      expect(baseline_lines).to include("Age disclosure recorded at purchase:")
      expect(baseline_lines).not_to include("non-refundable")
    end

    it "hides policy-held hidden, draft, archived, and live_money_proof_candidate included nights from public_only presentation while allowing authorized proof context and keeping full Resolver scope" do
      hidden_night = create(
        :event,
        :published,
        organization: organization,
        age_restriction: :twenty_one_plus,
        title: "Hidden Policy Night",
        policy_hold_at: Time.current,
        policy_hold_scope: "hidden",
        policy_hold_reason: "Synthetic hidden hold test",
        starts_at: 5.days.from_now
      )
      draft_night = create(
        :event,
        organization: organization,
        status: :draft,
        age_restriction: :twenty_one_plus,
        title: "Secret Draft Night",
        starts_at: 6.days.from_now
      )
      proof_night = create(
        :event,
        :published,
        organization: organization,
        age_restriction: :twenty_one_plus,
        live_money_proof_candidate: true,
        title: "[LIVE MONEY TEST] Proof Night",
        max_capacity: 1,
        starts_at: 7.days.from_now
      )
      archived_night = create(
        :event,
        organization: organization,
        status: :archived,
        age_restriction: :twenty_one_plus,
        title: "Archived Night",
        starts_at: 8.days.from_now
      )
      TicketTypeIncludedEvent.create!(ticket_type: pass_type, included_event: hidden_night, position: 3)
      TicketTypeIncludedEvent.create!(ticket_type: pass_type, included_event: draft_night, position: 4)
      TicketTypeIncludedEvent.create!(ticket_type: pass_type, included_event: proof_night, position: 5)
      TicketTypeIncludedEvent.create!(ticket_type: pass_type, included_event: archived_night, position: 6)

      public_event = described_class.for_event(pass_event, ticket_types: [pass_type], public_only: true)
      public_ids = public_event[:entries].map { |e| e[:admission_event_id] }
      expect(public_ids).to contain_exactly(night_two.id, night_three.id)
      expect(public_ids).not_to include(hidden_night.id, draft_night.id, proof_night.id, archived_night.id)

      public_tt = described_class.for_ticket_type(event: pass_event, ticket_type: pass_type, public_only: true)
      expect(public_tt[:total_nights_count]).to eq(3)
      expect(public_tt[:restricted_nights_count]).to eq(2)
      expect(public_tt[:entries].map { |e| e[:admission_event_id] }).to contain_exactly(night_two.id, night_three.id)

      # Authorized proof context includes proof nights while still excluding hidden, draft, and archived nights.
      proof_context_event = described_class.for_event(
        pass_event,
        ticket_types: [pass_type],
        public_only: true,
        allow_live_money_proof: true
      )
      expect(proof_context_event[:entries].map { |e| e[:admission_event_id] })
        .to contain_exactly(night_two.id, night_three.id, proof_night.id)

      # Resolver still preserves the complete eligible checkout pair scope (excluding archived).
      full_scope_ids = AgeRestrictions::Resolver.resolve_scope(event: pass_event, ticket_types: [pass_type])
        .map { |entry| entry.fetch("admission_event_id") }
      expect(full_scope_ids).to contain_exactly(night_two.id, night_three.id, hidden_night.id, draft_night.id, proof_night.id)

      # Private guest-list redaction keeps all eligible restricted night badges while stripping non-public metadata.
      redacted_tt = described_class.for_ticket_type(
        event: pass_event,
        ticket_type: pass_type,
        redact_non_public_pass_nights: true
      )
      expect(redacted_tt[:entries].map { |e| e[:admission_event_id] })
        .to contain_exactly(night_two.id, night_three.id, hidden_night.id, draft_night.id, proof_night.id)
      hidden_entry = redacted_tt[:entries].find { |e| e[:admission_event_id] == hidden_night.id }
      draft_entry = redacted_tt[:entries].find { |e| e[:admission_event_id] == draft_night.id }
      proof_entry = redacted_tt[:entries].find { |e| e[:admission_event_id] == proof_night.id }
      public_entry = redacted_tt[:entries].find { |e| e[:admission_event_id] == night_two.id }
      expect(hidden_entry).to include(badge: "21+ · photo ID required", admission_event_title: nil, admission_starts_at: nil)
      expect(draft_entry).to include(badge: "21+ · photo ID required", admission_event_title: nil, admission_starts_at: nil)
      expect(proof_entry).to include(badge: "21+ · photo ID required", admission_event_title: nil, admission_starts_at: nil)
      expect(public_entry[:admission_event_title]).to eq("Night 2: Club")
      expect(redacted_tt[:no_refund_notice]).to be_nil
    end

    it "renders ticket and pass-parent plain lines with approved no-refund terms only for exact covered records" do
      allow(LaunchCapabilities).to receive(:enabled?).and_call_original
      allow(LaunchCapabilities).to receive(:enabled?)
        .with(:age_no_refund_disclosure, organization_id: organization.id, policy_approval: anything)
        .and_return(true)

      order = create(
        :order,
        event: pass_event,
        status: :completed,
        age_acknowledgement_status: "acknowledged",
        age_acknowledged_at: Time.current,
        age_acknowledgement_scope: [
          {
            "selling_ticket_type_id" => pass_type.id,
            "admission_event_id" => night_two.id,
            "min_age" => 18,
            "rule_version" => 1,
            "disclosure_version" => "age-no-refund-v1",
            "no_refund_disclosed" => true
          },
          {
            "selling_ticket_type_id" => pass_type.id,
            "admission_event_id" => night_three.id,
            "min_age" => 21,
            "rule_version" => 1,
            "disclosure_version" => "age-no-refund-v1",
            "no_refund_disclosed" => true
          }
        ]
      )
      parent_ticket = create(:ticket, order: order, event: pass_event, ticket_type: pass_type)
      child_two = create(:ticket, order: order, event: night_two, ticket_type: pass_type, parent_ticket: parent_ticket)
      child_three = create(:ticket, order: order, event: night_three, ticket_type: pass_type, parent_ticket: parent_ticket)

      # Both restricted nights covered -> pass parent carries top-level no-refund notice and single ticket carries it.
      covered_parent = described_class.for_pass_parent(parent_ticket, children: [child_two, child_three], order: order)
      expect(covered_parent).to include(no_refund_disclosed: true, no_refund_notice: described_class::NO_REFUND_NOTICE)
      covered_parent_lines = described_class.plain_lines_for_ticket(covered_parent, pdf: true)
      expect(covered_parent_lines.count(described_class::NO_REFUND_NOTICE)).to eq(1)

      covered_child_lines = described_class.plain_lines_for_ticket(described_class.for_ticket(child_three, order: order), pdf: true)
      expect(covered_child_lines).to include("21+ · photo ID required", described_class::NO_REFUND_NOTICE)

      # Suppressing order evidence (e.g. unauthenticated viewer or transfer invite) strips no-refund notice.
      public_child = described_class.for_ticket(child_three, order: order, include_order_evidence: false)
      expect(public_child).to include(no_refund_disclosed: false, no_refund_notice: nil)
      expect(described_class.plain_lines_for_ticket(public_child, pdf: true)).to eq(["21+ · photo ID required"])

      # Tightening Night 2 after purchase leaves Night 3 covered without a blanket pass-level no-refund claim.
      night_two.update!(age_restriction: :twenty_one_plus)
      partial_parent = described_class.for_pass_parent(parent_ticket, children: [child_two.reload, child_three.reload], order: order)
      expect(partial_parent).to include(no_refund_disclosed: false, no_refund_notice: nil)
      partial_lines = described_class.plain_lines_for_ticket(partial_parent, pdf: true)
      expect(partial_lines).to include("3-Night Pass — Night 2: Club (21+ · photo ID required)")
      expect(partial_lines).to include("3-Night Pass — Night 3: Lounge (21+ · photo ID required)")
      expect(partial_lines).to include("  #{described_class::NO_REFUND_NOTICE}")
      expect(partial_lines).not_to include(described_class::NO_REFUND_NOTICE)
    end

    it "renders restricted nights for a pending pass order without fetching public visibility profiles" do
      order = create(:order, event: pass_event, status: :pending)
      create(:order_item, order: order, ticket_type: pass_type, item_kind: :ticket, quantity: 1, unit_price_cents: 1000, subtotal_cents: 1000)
      allow(OrganizerProfile).to receive(:verification_gate_enabled?).and_return(true)

      queries = []
      capture_profiles = lambda do |*args|
        payload = args.last
        queries << payload[:sql] if payload[:name] != "SCHEMA" && payload[:sql].include?("organizer_profiles")
      end
      result = ActiveSupport::Notifications.subscribed(capture_profiles, "sql.active_record") do
        described_class.for_order(Order.find(order.id))
      end

      expect(result.fetch(:entries).pluck(:admission_event_id)).to contain_exactly(night_two.id, night_three.id)
      expect(queries).to be_empty
    end

    it "bounds organizer_profile queries for historical included pass nights when the verification gate is enabled" do
      verified_profile = pass_event.organizer_profile
      verified_profile.update_columns(verification_status: OrganizerProfile.verification_statuses.fetch("verified"))
      extra_nights = 4.times.map do |idx|
        night = create(
          :event,
          :published,
          organization: organization,
          organizer_profile: verified_profile,
          age_restriction: :all_ages,
          title: "Historical Night #{idx + 4}",
          starts_at: (idx + 5).days.from_now
        )
        TicketTypeIncludedEvent.create!(ticket_type: pass_type, included_event: night, position: idx + 3)
        night
      end

      order = create(
        :order,
        event: pass_event,
        status: :completed,
        age_acknowledgement_status: "acknowledged",
        age_acknowledged_at: Time.current,
        age_acknowledgement_scope: extra_nights.map do |night|
          {
            "selling_ticket_type_id" => pass_type.id,
            "admission_event_id" => night.id,
            "min_age" => 18,
            "rule_version" => 1,
            "disclosure_version" => "age-photo-id-v1",
            "no_refund_disclosed" => false
          }
        end
      )
      create(:order_item, order: order, ticket_type: pass_type, item_kind: :ticket, quantity: 1, unit_price_cents: 1000, subtotal_cents: 1000)

      allow(OrganizerProfile).to receive(:verification_gate_enabled?).and_return(true)

      # Unpreloaded order: organizer_profile lookups must be bounded (at most 1 query, not N per included night).
      unpreloaded_order = Order.find(order.id)
      unpreloaded_queries = []
      callback = lambda do |_name, _start, _finish, _id, payload|
        sql = payload[:sql].to_s
        next if payload[:name] == "SCHEMA" || sql.start_with?("BEGIN", "COMMIT", "SAVEPOINT", "RELEASE")

        unpreloaded_queries << sql if sql.include?("organizer_profiles")
      end

      result = ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
        described_class.for_order(unpreloaded_order, tickets: [])
      end
      expect(unpreloaded_queries.size).to be <= 1
      expect(result.dig(:historical_acknowledgement, :entries).map { |e| e[:admission_event_title] })
        .to include(*extra_nights.map(&:title))

      # Already organizer-preloaded order: ZERO organizer_profile queries fired.
      preloaded_order = Order.includes(
        :event,
        order_items: { ticket_type: { ticket_type_included_events: { included_event: :organizer_profile } } }
      ).find(order.id)
      preloaded_queries = []
      preloaded_callback = lambda do |_name, _start, _finish, _id, payload|
        sql = payload[:sql].to_s
        next if payload[:name] == "SCHEMA" || sql.start_with?("BEGIN", "COMMIT", "SAVEPOINT", "RELEASE")

        preloaded_queries << sql if sql.include?("organizer_profiles")
      end

      preloaded_result = ActiveSupport::Notifications.subscribed(preloaded_callback, "sql.active_record") do
        described_class.for_order(preloaded_order, tickets: [])
      end
      expect(preloaded_queries).to be_empty
      expect(preloaded_result.dig(:historical_acknowledgement, :entries).map { |e| e[:admission_event_title] })
        .to include(*extra_nights.map(&:title))
    end
  end

  describe ".copy_for localization and fallback" do
    let(:ja_age_copy) do
      {
        emails: {
          age_disclosure: {
            heading: "年齢確認と身分証明書",
            photo_id_notice: "入場には写真付き身分証明書が必要です。",
            no_refund_notice: "条件を満たさない場合、返金はできません。",
            checkbox_label_18: "18歳以上の条件を確認しました。",
            checkbox_label_21: "21歳以上の条件を確認しました。",
            checkbox_label_mixed: "各公演の年齢条件を確認しました。",
            checkbox_label_18_no_refund: "18歳以上・返金不可を確認しました。",
            checkbox_label_21_no_refund: "21歳以上・返金不可を確認しました。",
            checkbox_label_mixed_no_refund: "各公演の年齢条件・返金不可を確認しました。"
          }
        }
      }
    end

    it "localizes notices and checkbox labels when locale is enabled and falls back to English when disabled or blank" do
      with_runtime_translations(:ja, ja_age_copy) do
        disabled_copy = described_class.copy_for(no_refund_disclosed: true, locale: "ja")
        expect(disabled_copy[:photo_id_notice]).to eq(described_class::PHOTO_ID_NOTICE)
        expect(disabled_copy[:no_refund_notice]).to eq(described_class::NO_REFUND_NOTICE)
        expect(disabled_copy[:checkbox_label_21]).to include("21+ age rule")

        with_locales_enabled(%w[en ja])
        enabled_copy = described_class.copy_for(no_refund_disclosed: true, locale: "ja")
        expect(enabled_copy).to include(
          heading: "年齢確認と身分証明書",
          photo_id_notice: "入場には写真付き身分証明書が必要です。",
          no_refund_notice: "条件を満たさない場合、返金はできません。",
          checkbox_label_18: "18歳以上・返金不可を確認しました。",
          checkbox_label_21: "21歳以上・返金不可を確認しました。",
          checkbox_label_mixed: "各公演の年齢条件・返金不可を確認しました。"
        )

        standard_copy = described_class.copy_for(no_refund_disclosed: false, locale: "ja")
        expect(standard_copy).to include(
          photo_id_notice: "入場には写真付き身分証明書が必要です。",
          no_refund_notice: nil,
          checkbox_label_18: "18歳以上の条件を確認しました。",
          checkbox_label_21: "21歳以上の条件を確認しました。",
          checkbox_label_mixed: "各公演の年齢条件を確認しました。"
        )
      end

      with_locales_enabled(%w[en ja])
      with_runtime_translations(:ja, emails: { age_disclosure: { photo_id_notice: "\u3000", checkbox_label_18: "  " } }) do
        fallback_copy = described_class.copy_for(no_refund_disclosed: false, locale: "ja")
        expect(fallback_copy[:photo_id_notice]).to eq(described_class::PHOTO_ID_NOTICE)
        expect(fallback_copy[:checkbox_label_18]).to include("18+ age rule")
      end
    end
  end
end

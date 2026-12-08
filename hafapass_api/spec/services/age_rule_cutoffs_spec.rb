# frozen_string_literal: true

require "rails_helper"

RSpec.describe AgeRuleCutoffs do
  describe AgeRuleCutoffs::Classifier do
    let(:event) { create(:event, :published, age_restriction: :eighteen_plus) }
    let(:ticket_type) { create(:ticket_type, event: event) }

    it "returns :ambiguous when no cutoff history exists on an already-restricted event (read-time fallback)" do
      # Pre-deploy pack on a restricted event: nothing has stamped a baseline
      # yet (the backfill is still running), so :eligible would be a bypass.
      expect(
        described_class.classify(
          admission_event_id: event.id,
          selling_ticket_type_id: ticket_type.id,
          upper_bound_at: 1.minute.ago,
          lower_bound_at: 10.minutes.ago
        )
      ).to eq(:ambiguous)
    end

    it "returns :eligible when no history exists on an all-ages event (read-time fallback)" do
      all_ages_event = create(:event, :published, age_restriction: :all_ages)
      all_ages_type = create(:ticket_type, event: all_ages_event)

      expect(
        described_class.classify(
          admission_event_id: all_ages_event.id,
          selling_ticket_type_id: all_ages_type.id,
          upper_bound_at: 1.minute.ago,
          lower_bound_at: 10.minutes.ago
        )
      ).to eq(:eligible)
    end

    it "returns :eligible when the entire bound interval is strictly before a known tightening" do
      cutoff_at = 1.hour.ago
      create_cutoff(ticket_type, revision: 2, previous: 0, current: 18, provenance: "locked_edit", effective_at: cutoff_at)

      expect(
        described_class.classify(
          admission_event_id: event.id,
          selling_ticket_type_id: ticket_type.id,
          upper_bound_at: cutoff_at - 1.second,
          lower_bound_at: nil
        )
      ).to eq(:eligible)
    end

    it "returns :post_cutoff when a server lower bound is at or after a tightening" do
      cutoff_at = 1.hour.ago
      create_cutoff(ticket_type, revision: 2, previous: 0, current: 18, provenance: "locked_edit", effective_at: cutoff_at)

      expect(
        described_class.classify(
          admission_event_id: event.id,
          selling_ticket_type_id: ticket_type.id,
          upper_bound_at: nil,
          lower_bound_at: cutoff_at + 1.second
        )
      ).to eq(:post_cutoff)
    end

    it "returns :ambiguous when the bounds straddle a tightening" do
      cutoff_at = 1.hour.ago
      create_cutoff(ticket_type, revision: 2, previous: 0, current: 18, provenance: "locked_edit", effective_at: cutoff_at)

      expect(
        described_class.classify(
          admission_event_id: event.id,
          selling_ticket_type_id: ticket_type.id,
          upper_bound_at: cutoff_at + 1.second,
          lower_bound_at: cutoff_at - 1.second
        )
      ).to eq(:ambiguous)
    end

    it "treats a preexisting_unknown baseline as ambiguous without historical evidence" do
      create_cutoff(ticket_type, revision: 1, previous: 18, current: 18, provenance: "preexisting_unknown", effective_at: nil)

      expect(
        described_class.classify(
          admission_event_id: event.id,
          selling_ticket_type_id: ticket_type.id,
          lower_bound_at: 10.minutes.ago,
          upper_bound_at: 1.minute.ago
        )
      ).to eq(:ambiguous)
    end

    it "handles a backward client-clock jump by relying only on server bounds" do
      cutoff_at = 2.hours.ago
      create_cutoff(ticket_type, revision: 2, previous: 0, current: 18, provenance: "locked_edit", effective_at: cutoff_at)

      # Client claimed an impossibly old `occurred_at`; only the server lower
      # bound of cutoff+2h should decide, and we expect post_cutoff.
      expect(
        described_class.classify(
          admission_event_id: event.id,
          selling_ticket_type_id: ticket_type.id,
          upper_bound_at: nil,
          lower_bound_at: cutoff_at + 2.hours
        )
      ).to eq(:post_cutoff)
    end

    it "treats a tightening-then-relaxation (0->18->0) as eligible for sales during the relaxed segment" do
      t_tighten = 2.hours.ago
      t_relax = 1.hour.ago
      create_cutoff(ticket_type, revision: 2, previous: 0, current: 18, provenance: "locked_edit", effective_at: t_tighten)
      create_cutoff(ticket_type, revision: 3, previous: 18, current: 0, provenance: "locked_edit", effective_at: t_relax)

      # A sale issued and sealed after the relaxation is in the all-ages
      # segment again.
      expect(
        described_class.classify(
          admission_event_id: event.id,
          selling_ticket_type_id: ticket_type.id,
          upper_bound_at: t_relax + 10.minutes,
          lower_bound_at: t_relax + 5.minutes
        )
      ).to eq(:eligible)
    end

    it "classifies a tightening from 18 to 21 as post_cutoff for sales inside the 18+ window" do
      t_tighten = 1.hour.ago
      create_cutoff(ticket_type, revision: 2, previous: 18, current: 21, provenance: "locked_edit", effective_at: t_tighten)

      # The previous rule was already 18+, so a sale in the pre-tightening
      # window is still restricted.
      expect(
        described_class.classify(
          admission_event_id: event.id,
          selling_ticket_type_id: ticket_type.id,
          upper_bound_at: t_tighten - 10.minutes,
          lower_bound_at: t_tighten - 15.minutes
        )
      ).to eq(:post_cutoff)
    end

    it "classifies a sale in the 18+ window before an 18->0 relaxation as post_cutoff" do
      t_relax = 1.hour.ago
      create_cutoff(ticket_type, revision: 2, previous: 18, current: 0, provenance: "locked_edit", effective_at: t_relax)

      expect(
        described_class.classify(
          admission_event_id: event.id,
          selling_ticket_type_id: ticket_type.id,
          upper_bound_at: t_relax - 10.minutes,
          lower_bound_at: t_relax - 15.minutes
        )
      ).to eq(:post_cutoff)
    end

    def create_cutoff(ticket_type, revision:, previous:, current:, provenance:, effective_at:)
      AgeRuleCutoff.create!(
        admission_event_id: ticket_type.event_id,
        selling_ticket_type_id: ticket_type.id,
        revision: revision, previous_min_age: previous, current_min_age: current,
        provenance: provenance, effective_at: effective_at, observed_at: Time.current
      )
    end
  end

  describe AgeRuleCutoffs::PackFence do
    let(:event) { create(:event, :published) }
    let(:ticket_type) { create(:ticket_type, event: event) }

    it "returns no blocking packs when no pack exists" do
      expect(described_class.blocking_packs(event: event, affected_ticket_type_ids: [ticket_type.id])).to be_empty
    end

    it "flags an open unconfirmed pack whose lines include an affected type" do
      pack = create_pack(event: event, ticket_type: ticket_type, pack_version: 2,
        handoff_confirmed_at: nil, voided_at: nil, closed_at: nil,
        expires_at: 30.minutes.from_now)

      expect(described_class.blocking_packs(event: event, affected_ticket_type_ids: [ticket_type.id])).to eq([pack.id])
    end

    it "ignores a pack whose handoff is confirmed" do
      pack = create_pack(event: event, ticket_type: ticket_type, pack_version: 2,
        handoff_confirmed_at: 10.minutes.ago, voided_at: nil, closed_at: nil,
        handoff_journal_digest: "a" * 64, handoff_journal_entries: [],
        expires_at: 30.minutes.from_now)

      expect(described_class.blocking_packs(event: event, affected_ticket_type_ids: [pack.lines.first.fetch("ticket_type_id")])).to be_empty
    end

    it "flags a manager-voided pack whose cashier has not confirmed the stop" do
      pack = create_pack(event: event, ticket_type: ticket_type, pack_version: 2,
        handoff_confirmed_at: nil, voided_at: 5.minutes.ago, closed_at: 5.minutes.ago,
        expires_at: 30.minutes.from_now)

      expect(described_class.blocking_packs(event: event, affected_ticket_type_ids: [ticket_type.id])).to eq([pack.id])
    end

    it "ignores a pack whose expires_at has passed (server expiry clears the fence)" do
      pack = create_pack(event: event, ticket_type: ticket_type, pack_version: 2,
        handoff_confirmed_at: nil, voided_at: nil, closed_at: nil,
        expires_at: 1.minute.ago)

      expect(described_class.blocking_packs(event: event, affected_ticket_type_ids: [ticket_type.id])).to be_empty
    end

    def create_pack(event:, ticket_type:, **attrs)
      OfflineCashPack.create!(
        event: event, seller: event.organizer_profile.user,
        device_id: SecureRandom.uuid, sales_location: "Door",
        opens_at: 1.hour.ago,
        lines: [{ ticket_type_id: ticket_type.id, name: ticket_type.name,
          unit_price_cents: ticket_type.price_cents, allocation_id: 0,
          quantity: 1, remaining: 1, max_per_order: nil,
          min_age: 0, rule_version: event.age_rule_version }],
        **attrs
      )
    end
  end
end

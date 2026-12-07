# frozen_string_literal: true

# p1.07 shared services for the effective-rule cutoff history. Callers are:
#
# * `Recorder` — invoked from locked age edits (event rule change today, type
#   override once p1.08 lands) to persist a cutoff row per affected direct and
#   referencing pass pair under the exact same lock prefix as the edit.
# * `PackFence` — looks up outstanding signed packs that reference affected
#   ticket types before a tightening write and returns the blocking pack IDs so
#   the organizer screen can show them.
# * `Classifier` — consulted by the offline cash classifier to decide whether a
#   journal sale sits before or after a given cutoff interval. Called under
#   the owning order's event lock prefix.
# * `Backfill` — bounded resumable job that stamps `preexisting_unknown`
#   baselines for every direct and referencing pass pair that already has an
#   active restriction at the first compatible deploy, preserving newer locked
#   edits.
module AgeRuleCutoffs
  class LockSetChanged < Passes::Locking::LockSetChanged; end

  TIGHTENING_NONE = 0

  # `Event#age_restriction` is an enum (0/1/2); the cutoff rows store the
  # actual minimum age (0/18/21). Translate explicitly so the single source
  # of truth for the mapping lives beside the recorder.
  MIN_AGE_BY_ENUM = { 0 => 0, 1 => 18, 2 => 21 }.freeze

  def self.min_age_for_enum(enum_value)
    MIN_AGE_BY_ENUM.fetch(Integer(enum_value))
  end

  module Recorder
    module_function

    # Records a cutoff row for each affected (admission_event, selling_ticket_type)
    # pair in the same transaction as the age-restriction write. Callers must
    # already hold the rank-1 → rank-2 → rank-5 lock prefix from the fence.
    # `previous_min_age` and `current_min_age` are the `age_restriction` enum
    # values from the event before/after the edit (0/1/2). The translation to
    # the stored minimum age (0/18/21) lives in AgeRuleCutoffs::min_age_for_enum.
    def record_locked_edit!(event:, previous_min_age:, current_min_age:, selling_ticket_type_ids:, effective_at: Time.current, observed_at: Time.current)
      return [] if Array(selling_ticket_type_ids).empty?

      selling_ticket_type_ids = Array(selling_ticket_type_ids).map(&:to_i).uniq.sort
      selling_ticket_type_ids.map do |ticket_type_id|
        AgeRuleCutoff.create!(
          admission_event_id: event.id,
          selling_ticket_type_id: ticket_type_id,
          revision: event.age_rule_version,
          previous_min_age: AgeRuleCutoffs.min_age_for_enum(previous_min_age),
          current_min_age: AgeRuleCutoffs.min_age_for_enum(current_min_age),
          provenance: "locked_edit",
          effective_at: effective_at,
          observed_at: observed_at
        )
      end
    end

    def record_preexisting_unknown!(event:, selling_ticket_type_id:, observed_at: Time.current)
      current = AgeRuleCutoffs.min_age_for_enum(event.age_restriction_before_type_cast)
      AgeRuleCutoff.create!(
        admission_event_id: event.id,
        selling_ticket_type_id: selling_ticket_type_id,
        revision: event.age_rule_version,
        previous_min_age: current,
        current_min_age: current,
        provenance: "preexisting_unknown",
        effective_at: nil,
        observed_at: observed_at
      )
    end
  end

  module PackFence
    module_function

    # Returns the IDs of still-blocking packs whose lines include any of the
    # affected ticket types. A pack blocks when it is unconfirmed, not expired,
    # and either open or manager-voided without the cashier handoff that clears
    # the fence. Callers hold the event lock before asking.
    def blocking_packs(event:, affected_ticket_type_ids:, now: Time.current)
      return [] if Array(affected_ticket_type_ids).empty?

      affected_ids = Array(affected_ticket_type_ids).map(&:to_i).to_set
      event.offline_cash_packs
        .where(handoff_confirmed_at: nil)
        .where("expires_at > ?", now)
        .find_each.select do |pack|
          pack.blocks_tightening?(now: now) &&
            pack.lines.any? { |line| affected_ids.include?(Integer(line.fetch("ticket_type_id"))) }
        end.map(&:id)
    end

    # Returns the selling-event IDs of every pass type that includes the given
    # admission event. The caller locks these events before rank-5 to serialise
    # a night edit against a pass-inclusion update.
    def pass_selling_event_ids_for(admission_event_id)
      TicketTypeIncludedEvent
        .joins(:ticket_type)
        .where(included_event_id: admission_event_id)
        .distinct
        .pluck("ticket_types.event_id")
    end

    # The set of ticket type IDs whose effective rule follows this admission
    # event's rule: the direct event's ticket types plus every pass type that
    # includes it. Used for the pack fence and for cutoff provenance writes.
    def affected_ticket_type_ids_for(admission_event_id)
      direct_ids = TicketType.where(event_id: admission_event_id).pluck(:id)
      pass_ids = TicketTypeIncludedEvent
        .where(included_event_id: admission_event_id)
        .distinct
        .pluck(:ticket_type_id)
      (direct_ids + pass_ids).uniq
    end
  end

  module Classifier
    # Per-line classification for a journal upload. `bounds` is a hash with
    # optional `:upper_bound_at` and `:lower_bound_at` instants that prove the
    # earliest and latest possible server moments at which the sale occurred.
    # The result is one of:
    #
    # * `:eligible` — the entire possible interval sits inside an all-ages
    #   window with no overlapping tightening.
    # * `:post_cutoff` — the interval is proven to be at or after a known
    #   tightening cutoff.
    # * `:ambiguous` — no trusted bound is available, or the interval straddles
    #   a cutoff; routed to manager reconciliation with no automatic admission.
    #
    # The `preexisting_unknown` baseline is treated as a restricted rule
    # without a known effective instant: only a pre-cutoff proof citing
    # historical evidence can admit a sale under that baseline.
    POSSIBLE_RESULTS = %i[eligible post_cutoff ambiguous].freeze

    module_function

    def classify(admission_event_id:, selling_ticket_type_id:, upper_bound_at: nil, lower_bound_at: nil)
      history = AgeRuleCutoff.ordered_pair_history(
        admission_event_id: admission_event_id,
        selling_ticket_type_id: selling_ticket_type_id
      ).to_a
      return :eligible if history.empty?

      preexisting_unknown = history.any? { |row| row.provenance == "preexisting_unknown" && row.current_min_age.positive? }
      tightenings = history.select { |row| row.provenance != "preexisting_unknown" && row.tightening? }

      if tightenings.any?
        return :post_cutoff if lower_bound_at && tightenings.any? { |row| lower_bound_at >= row.effective_at }
        return :eligible if upper_bound_at && tightenings.all? { |row| upper_bound_at < row.effective_at } && !preexisting_unknown
        return :ambiguous
      end

      return :ambiguous if preexisting_unknown

      :eligible
    end
  end
end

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
    # Per-line classification of a journal upload's possible sale interval
    # against the pair's rule timeline. Returns:
    #
    # * `:eligible` — the entire `[lower_bound_at, upper_bound_at]` interval
    #   lies inside a proven all-ages (`min_age == 0`) segment of the rule
    #   timeline.
    # * `:post_cutoff` — the entire interval is proven to lie at or after a
    #   known tightening into a restricted segment.
    # * `:ambiguous` — any other case, including unknown baselines, straddles
    #   a cutoff, or a missing server-side bound. Routed to manager
    #   reconciliation with no automatic admission.
    FAR_FUTURE = Time.at((1 << 62) - 1).utc.freeze

    module_function

    def classify(admission_event_id:, selling_ticket_type_id:, upper_bound_at: nil, lower_bound_at: nil)
      # If both bounds are missing the sale time is entirely unprovable and
      # the whole tender routes to review. A single missing bound degrades
      # gracefully: a missing lower is treated as the epoch (unknown past),
      # a missing upper is treated as unbounded (no finite upper).
      return :ambiguous if upper_bound_at.nil? && lower_bound_at.nil?

      lower = lower_bound_at ? lower_bound_at.to_time.utc : Time.at(0).utc
      upper = upper_bound_at&.to_time&.utc
      return :ambiguous if upper && lower > upper

      segments = build_segments(admission_event_id: admission_event_id, selling_ticket_type_id: selling_ticket_type_id)
      return read_time_fallback(admission_event_id: admission_event_id, selling_ticket_type_id: selling_ticket_type_id) if segments.nil?

      # Walk the timeline and see whether the whole bounds interval sits
      # inside a single proven all-ages or restricted segment. Segments are
      # modelled as half-open `[starts_at, ends_at)` so the first instant of
      # a tightening belongs to the new rule and nothing falls into a
      # 1-second dead zone. A missing upper (unbounded future) is only
      # covered by the tail segment whose `ends_at` is FAR_FUTURE.
      covering = segments.select do |segment|
        next false unless segment[:starts_at] <= lower

        if upper.nil?
          segment[:ends_at] == FAR_FUTURE
        else
          upper < segment[:ends_at]
        end
      end
      return :ambiguous if covering.empty?

      min_age = covering.first.fetch(:min_age)
      min_age.zero? ? :eligible : :post_cutoff
    end

    # Builds the ordered piecewise-constant rule timeline for a pair from its
    # ordered history. A `preexisting_unknown` baseline marks the pre-first-
    # change window as unprovable (we know the current rule but not when it
    # became current), so sales inside that window cannot classify eligible
    # or post_cutoff without a proven effective_at anchor.
    def build_segments(admission_event_id:, selling_ticket_type_id:)
      history = AgeRuleCutoff.ordered_pair_history(
        admission_event_id: admission_event_id,
        selling_ticket_type_id: selling_ticket_type_id
      ).to_a
      return nil if history.empty?

      changes = history.reject { |row| row.provenance == "preexisting_unknown" }
      baseline_row = history.find { |row| row.provenance == "preexisting_unknown" }

      # Seed the walk. With a known first change we proved the previous
      # rule, so the pre-first-change window is provable. Without changes,
      # only an unknown baseline remains and nothing about the timeline is
      # provable.
      initial_min_age = if baseline_row
        baseline_row.current_min_age
      elsif changes.any?
        changes.first.previous_min_age
      else
        return nil
      end

      segments = []
      # Use the UTC epoch as the "unbounded past" sentinel so Time comparisons
      # work; the pre-baseline segment that this produces is dropped below.
      far_past = Time.at(0).utc
      current_start = baseline_row ? nil : far_past
      current_min_age = initial_min_age

      changes.each do |row|
        # Half-open intervals `[starts_at, ends_at)` — the effective instant
        # belongs to the new rule and the prior segment ends exactly there.
        segments << { starts_at: current_start || far_past, ends_at: row.effective_at,
          min_age: current_min_age, provable: !(baseline_row && current_start.nil?) }
        current_start = row.effective_at
        current_min_age = row.current_min_age
      end
      # The tail segment after the last change is provable; a bare
      # preexisting_unknown baseline with no changes leaves the whole
      # timeline unprovable.
      final_provable = !(baseline_row && current_start.nil?)
      segments << { starts_at: current_start || far_past, ends_at: FAR_FUTURE,
        min_age: current_min_age, provable: final_provable }

      # The pre-baseline segment, if any, is not provable so filter it out:
      # the classifier cannot certify it either way.
      segments.reject! { |segment| !segment[:provable] }
      segments
    end

    def read_time_fallback(admission_event_id:, selling_ticket_type_id:)
      event = Event.find_by(id: admission_event_id)
      ticket_type = TicketType.find_by(id: selling_ticket_type_id)
      return :ambiguous unless event && ticket_type

      # The resolver returns `nil` for all-ages — coerce to 0 so the comparison
      # below is unambiguous.
      min_age = begin
        AgeRestrictions::Resolver.effective_min_age(event: event, ticket_type: ticket_type).to_i
      rescue StandardError
        AgeRuleCutoffs.min_age_for_enum(event.age_restriction_before_type_cast)
      end
      min_age.positive? ? :ambiguous : :eligible
    end
  end
end

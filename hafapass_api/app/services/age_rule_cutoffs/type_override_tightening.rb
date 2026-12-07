# frozen_string_literal: true

module AgeRuleCutoffs
  class TypeOverrideTightening
    Result = Data.define(:changed, :warnings)

    class << self
      def call(ticket_type:, previous_override:, new_override:, actor:, now: Time.current)
        new(ticket_type: ticket_type, previous_override: previous_override,
          new_override: new_override, actor: actor, now: now).call
      end

      def effective_min_age_for(admission_event, override)
        effective_min_age_for_enum(admission_event.age_restriction_before_type_cast, override)
      end

      def effective_min_age_for_enum(event_enum, override)
        event_age = (AgeRuleCutoffs.min_age_for_enum(Integer(event_enum)) rescue 0) || 0
        override_age = override ? (AgeRestrictions::Resolver::MIN_AGES[override] || 0) : 0
        [event_age, override_age].max
      end
    end

    def initialize(ticket_type:, previous_override:, new_override:, actor:, now:)
      @ticket_type = ticket_type
      @previous_override = previous_override
      @new_override = new_override
      @actor = actor
      @now = now
    end

    def call
      admission_events = resolve_admission_events
      return Result.new(changed: false, warnings: []) if admission_events.empty?

      changed_pairs = build_changed_pairs(admission_events)
      return Result.new(changed: false, warnings: []) if changed_pairs.empty?

      tightened_pairs = changed_pairs.select { |p| p[:current_min_age] > p[:previous_min_age] }
      warnings = tightened_pairs.any? ? door_proximity_warnings(admission_events) : []

      affected_events = changed_pairs.map { |p| p[:admission_event] }.uniq(&:id)
      bump_revisions_and_manifests!(affected_events)
      record_cutoffs!(changed_pairs, affected_events)

      if tightened_pairs.any?
        create_changes_and_dispatches!(tightened_pairs)
        log_audit!(tightened_pairs)
      end

      Result.new(changed: true, warnings: warnings)
    end

    private

    def resolve_admission_events
      if @ticket_type.pass?
        @ticket_type.ticket_type_included_events
          .includes(:included_event)
          .filter_map(&:included_event)
          .select { |e| e.eligible_pass_night? && e.ever_published? }
      else
        event = @ticket_type.event
        event&.ever_published? ? [event] : []
      end
    end

    def build_changed_pairs(admission_events)
      admission_events.filter_map do |admission_event|
        previous_min = self.class.effective_min_age_for(admission_event, @previous_override)
        current_min = self.class.effective_min_age_for(admission_event, @new_override)
        next if previous_min == current_min

        {
          admission_event: admission_event,
          previous_min_age: previous_min,
          current_min_age: current_min,
          selling_ticket_type_id: @ticket_type.id
        }
      end
    end

    def bump_revisions_and_manifests!(admission_events)
      admission_events.each do |event|
        next unless event.ever_published?
        event.increment!(:age_rule_version)
        Event.where(id: event.id).update_all("admission_manifest_generation = admission_manifest_generation + 1")
      end
    end

    def record_cutoffs!(changed_pairs, affected_events)
      published_ids = affected_events.select(&:ever_published?).map(&:id).to_set
      changed_pairs.each do |pair|
        admission_event = pair[:admission_event]
        next unless published_ids.include?(admission_event.id)

        AgeRuleCutoff.create!(
          admission_event_id: admission_event.id,
          selling_ticket_type_id: pair[:selling_ticket_type_id],
          revision: admission_event.age_rule_version,
          previous_min_age: pair[:previous_min_age],
          current_min_age: pair[:current_min_age],
          provenance: "locked_edit",
          effective_at: @now,
          observed_at: @now
        )
      end
    end

    def create_changes_and_dispatches!(tightened_pairs)
      pairs_by_event = tightened_pairs.group_by { |p| p[:admission_event].id }

      pairs_by_event.each do |_event_id, pairs|
        admission_event = pairs.first[:admission_event]
        before_rules = pairs.map do |p|
          { "selling_ticket_type_id" => p[:selling_ticket_type_id],
            "admission_event_id" => admission_event.id,
            "min_age" => p[:previous_min_age],
            "rule_version" => admission_event.age_rule_version - 1 }
        end.sort_by { |r| [r["selling_ticket_type_id"], r["admission_event_id"]] }

        after_rules = pairs.map do |p|
          { "selling_ticket_type_id" => p[:selling_ticket_type_id],
            "admission_event_id" => admission_event.id,
            "min_age" => p[:current_min_age],
            "rule_version" => admission_event.age_rule_version }
        end.sort_by { |r| [r["selling_ticket_type_id"], r["admission_event_id"]] }

        event_change = admission_event.event_changes.create!(
          actor_user: @actor,
          change_type: "age_restriction_changed",
          reason: "Age rule tightened on ticket type",
          urgent: true,
          before_data: { "rules" => before_rules },
          after_data: { "rules" => after_rules, "effective_at" => @now.iso8601 },
          occurred_at: @now
        )
        event_change.dispatch_notice!
      end
    end

    def log_audit!(tightened_pairs)
      AuditLogger.record!(
        action: "ticket_type.age_rule_tightened",
        auditable: @ticket_type,
        actor: @actor,
        before_data: { age_restriction_override: @previous_override },
        after_data: { age_restriction_override: @new_override },
        metadata: {
          ticket_type_id: @ticket_type.id,
          admission_event_ids: tightened_pairs.map { |p| p[:admission_event].id }.uniq,
          previous_override: @previous_override,
          new_override: @new_override
        }
      )
    end

    def door_proximity_warnings(admission_events)
      warnings = []
      admission_events.each do |event|
        next unless event.ever_published?

        opens_at = event.doors_open_at || event.starts_at
        next unless opens_at

        hours_until_open = (opens_at - @now) / 1.hour
        if hours_until_open <= 0
          warnings << "doors_open:#{event.id}"
        elsif hours_until_open <= 24
          warnings << "doors_near:#{event.id}"
        end
      end
      warnings
    end
  end
end

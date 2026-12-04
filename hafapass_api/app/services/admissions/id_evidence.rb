# frozen_string_literal: true

module Admissions
  module IdEvidence
    FORMAT = 1
    CHECKED_OUTCOMES = %w[ok legacy_verify].freeze
    SCOPE_KEYS = %w[credential_hash min_age rule_version service_day].freeze

    class VerificationRequired < Ticket::AdmissionError
      attr_reader :scope

      def initialize(scope)
        @scope = scope
        super("Check photo ID before admitting this ticket")
      end
    end

    module_function

    def credential_hash(ticket)
      Digest::SHA256.hexdigest(ticket.scan_credential)
    end

    def rule(event, ticket_type)
      min_age = AgeRestrictions::Resolver.effective_min_age(event: event, ticket_type: ticket_type)
      return unless min_age

      { "min_age" => min_age, "rule_version" => event.age_rule_version, "timezone" => event.timezone }
    end

    def scope(ticket, event:, at:)
      presented_scope(rule(event, ticket.ticket_type), credential_hash(ticket), event.occupancy_day_for(at))
    end

    def presented_scope(rule, hash, day)
      return unless rule && [18, 21].include?(rule["min_age"]) && rule["rule_version"].is_a?(Integer) && rule["rule_version"].positive?

      rule.slice("min_age", "rule_version").merge("credential_hash" => hash, "service_day" => day.iso8601)
    end

    def typed?(input)
      input[:id_check_capable] == true || submitted_check?(input)
    end

    def submitted_check?(input)
      input.key?(:id_check_outcome) || input.key?(:id_check)
    end

    def matches?(input, scope, outcome:)
      scope && input[:id_check_outcome] == outcome && normalized_scope(input[:id_check]) == scope
    end

    # Hash submitted values, including malformed ones, independently of the
    # classification decided under the lock. Absence preserves old UUIDs.
    def fingerprint(input)
      values = input.slice(:id_check_capable, :id_check_outcome, :id_check, :manifest_digest)
      return if values.empty?

      if values[:id_check].is_a?(Hash)
        values[:id_check] = normalized_scope(values[:id_check])
      end
      Digest::SHA256.hexdigest(ManifestBuilder.canonical_json(values))
    end

    def normalized_scope(value)
      value.stringify_keys.slice(*SCOPE_KEYS) if value.is_a?(Hash)
    end

    def attributes(outcome, scope = nil)
      return {} unless outcome

      {
        id_check_outcome: outcome,
        id_check_min_age: scope&.fetch("min_age"),
        id_check_rule_version: scope&.fetch("rule_version"),
        id_check_service_day: scope&.fetch("service_day")
      }
    end

    def require_ok!(input, scope)
      return {} unless scope
      raise VerificationRequired, scope unless matches?(input, scope, outcome: "ok")

      attributes("ok", scope).merge(credential_hash: scope.fetch("credential_hash"))
    end

    def reusable(event)
      event.admission_actions.result_accepted
        .where(id_check_outcome: CHECKED_OUTCOMES, retention_anonymized_at: nil)
        .where("kind = :admit OR (kind = :override AND reason_code = 'lead_override_admitted')",
          admit: AdmissionAction.kinds.fetch("admit"), override: AdmissionAction.kinds.fetch("override"))
        .where.not(id: event.admission_actions.kind_reverse.result_accepted.select(:reverses_action_id))
    end

    def covered?(ticket, event, scope, at:, live:)
      chronological_coverage(event, at: at, live: live).where(ticket_id: ticket.id,
        id_check_service_day: scope.fetch("service_day"), credential_hash: scope.fetch("credential_hash"))
        .where(id_check_min_age: scope.fetch("min_age")..).exists?
    end

    def chronological_coverage(event, at:, live:)
      live_admission = "metadata @> '{\"live_id_admission\": true}'"
      if live
        reusable(event).where("CASE WHEN #{live_admission} THEN received_at ELSE occurred_at END <= ?", at)
      else
        reusable(event).where(occurred_at: ..at).where("NOT (#{live_admission}) OR received_at <= ?", at)
      end
    end

    def coverage_json(action)
      {
        credential_hash: action.credential_hash, min_age: action.id_check_min_age,
        rule_version: action.id_check_rule_version, service_day: action.id_check_service_day.iso8601,
        outcome: action.id_check_outcome
      }
    end

    def denials(event)
      event.admission_actions.kind_id_denied.result_accepted.where(retention_anonymized_at: nil)
        .includes(:actor_user, scanner_device: :user)
    end

    def denial_json(action)
      staff = action.scanner_device&.user || action.actor_user
      {
        occurred_at: action.occurred_at.iso8601(6),
        staff: staff && [staff.first_name, staff.last_name].compact.join(" ").presence
      }.compact
    end

    # Standard service day is the zoned midnight of (at - 5h), plus 5h.
    # A single-session interval can interrupt it or extend past it.
    def service_day_ends_at(event, at)
      window = event.single_session_occupancy_window
      return window.end + Rational(1, 1_000_000) if window&.cover?(at)

      tz = event.event_time_zone
      day = event.occupancy_day_for(at)
      next_day = day + 1
      rollover = tz.local(next_day.year, next_day.month, next_day.day) + Event::RE_ENTRY_ROLLOVER_HOUR.hours
      if window && at < window.begin && event.occupancy_day_for(window.begin) != day
        return [rollover, window.begin].min
      end

      rollover
    end

    def historical_service_day(manifest, at)
      meta = manifest.payload.fetch("event")
      window_start = meta["single_session_service_day_starts_at"]
      window_end = meta["single_session_service_day_ends_at"]
      if window_start && window_end && at >= Time.iso8601(window_start) && at < Time.iso8601(window_end)
        return Date.iso8601(meta.fetch("single_session_service_day"))
      end

      timezone = meta.fetch("timezone").presence || "Pacific/Guam"
      (at - Event::RE_ENTRY_ROLLOVER_HOUR.hours).in_time_zone(timezone).to_date
    end
  end
end

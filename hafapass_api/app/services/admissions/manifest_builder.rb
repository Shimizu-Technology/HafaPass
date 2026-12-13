# frozen_string_literal: true

require "digest"

module Admissions
  class ManifestBuilder
    class ManifestError < StandardError; end

    MAX_LIFETIME = 24.hours
    EVENT_GRACE = 12.hours
    SCHEMA_VERSION = 2
    # Cancellation, refund, transfer, seat exchange and buyer rotation each
    # replace a ticket's scan credential. Recent replaced codes stay on the
    # signed list so an offline phone refuses an old screenshot in red instead
    # of treating it as a possibly newer sale. Older clients ignore the field.
    PRIOR_CREDENTIAL_LIMIT = 4
    # Bump when the shape/content of sponsor_comp_label in the signed manifest
    # changes so a pre-upgrade confirmation key cannot certify a post-upgrade
    # manifest. Included in source_digest only; schema_version stays at 2.
    SPONSOR_MARKER_FORMAT = 1

    def self.call(**)
      new(**).call
    end

    def initialize(event:, actor:)
      @event = event
      @actor = actor
    end

    def call
      manifest = nil
      AdmissionManifest.transaction do
        event.lock!
        raise ManifestError, "Only published events can issue scanner manifests" unless event.published?

        @generated_at = Time.current
        tickets = manifest_tickets
        source_digest = digest_for(source_payload(tickets))
        manifest = event.admission_manifests.order(version: :desc).first
        if manifest&.source_digest == source_digest && manifest.key_id == ManifestSigner.key_id && !manifest.expired?
          next
        end

        version = manifest ? manifest.version + 1 : 1
        generated_at = @generated_at
        expires_at = manifest_expiration(generated_at)
        payload = {
          schema_version: SCHEMA_VERSION,
          **age_rule_markers,
          event: event_payload,
          version: version,
          generated_at: generated_at.iso8601(6),
          expires_at: expires_at.iso8601(6),
          tickets: tickets
        }
        digest = digest_for(payload)
        signature = ManifestSigner.sign(digest)
        raise ManifestError, "The event admission window has ended" if expires_at <= Time.current

        manifest = event.admission_manifests.create!(
          organization: event.organization,
          generated_by_user: actor,
          version: version,
          source_digest: source_digest,
          digest: digest,
          signature: signature,
          key_id: ManifestSigner.key_id,
          algorithm: ManifestSigner::ALGORITHM,
          payload: payload,
          ticket_count: tickets.length,
          generated_at: generated_at,
          expires_at: expires_at
        )
      end
      manifest
    rescue ActiveRecord::RecordInvalid => e
      raise ManifestError, e.record.errors.full_messages.to_sentence
    end

    def self.canonical_json(value)
      case value
      when Hash
        "{#{value.stringify_keys.sort.map { |key, item| "#{JSON.generate(key)}:#{canonical_json(item)}" }.join(",")}}"
      when Array
        "[#{value.map { |item| canonical_json(item) }.join(",")}]"
      else
        # Explicit protocol encoding matches browser JSON.stringify; Rails'
        # HTML-safe escaping would change manifest digest/signature bytes.
        JSON.generate(value)
      end
    end

    private

    attr_reader :event, :actor

    def manifest_tickets
      re_entry_enabled = event.re_entry_enabled?
      required_waivers_by_event = Waivers::TicketStatus.required_waivers_by_event_for_event(event)
      has_required_waivers = required_waivers_by_event.any?
      parent_preloads = [:pending_refund_tickets, :inventory_retention,
        { inventory_allocation: { sponsor_package: :sponsor } }]
      order_preloads = [:disputes, :refunds, :payments, { registration_responses: :registration_question }]
      preloads = [:ticket_type, :inventory_retention, :pending_refund_tickets,
        { inventory_allocation: { sponsor_package: :sponsor } }]
      if has_required_waivers
        preloads << :waiver_acceptances
        parent_preloads += [:waiver_acceptances, { order: :waiver_acceptances }]
        order_preloads << :waiver_acceptances
      end
      preloads << { parent_ticket: parent_preloads }
      preloads << { order: order_preloads }
      preloads << { event_seat: { venue_seat: { seating_row: :seating_section } } }
      preloads << :last_entry_device if re_entry_enabled

      event.tickets.scannable.preload(*preloads).order(:id).map do |ticket|
        entry = {
          ticket_id: ticket.id,
          code: "HP-T#{ticket.id}",
          credential_hash: Digest::SHA256.hexdigest(ticket.scan_credential),
          ticket_type: [ticket.ticket_type.name, ticket.seat_label].compact.join(" · "),
          seat: ticket.seat_label,
          state: admission_state(ticket),
          reversed_admission_action_uuids: reversed_admissions_by_ticket.fetch(ticket.id, [])
        }
        prior_hashes = prior_credential_hashes(ticket)
        entry[:prior_credential_hashes] = prior_hashes if prior_hashes.any?
        if re_entry_enabled
          entry.merge!(
            occupancy_state: ticket.occupancy_state,
            occupancy_day: ticket.occupancy_day&.iso8601,
            last_entry_at: ticket.last_entry_at&.iso8601(6),
            last_entry_gate: ticket.last_entry_device&.name,
            last_exit_at: ticket.last_exit_at&.iso8601(6),
            re_entry_count: ticket.re_entry_count,
            re_entry_conflict_flagged: ticket.re_entry_conflict_flagged
          )
        elsif entry[:state] == "admitted"
          prior_entry_at = (ticket.last_entry_at || ticket.checked_in_at)&.iso8601(6)
          if prior_entry_at
            entry[:checked_in_at] = prior_entry_at
            entry[:last_entry_at] = prior_entry_at
          end
        end
        payload = DoorPayload.call(ticket, required_waivers_by_event: required_waivers_by_event, event: event)
        if (rule = payload[:id_check])
          day = event.occupancy_day_for(@generated_at)
          payload[:id_check_scope] = IdEvidence.presented_scope(rule, entry.fetch(:credential_hash), day)
          proof = age_coverage_by_ticket[ticket.id]&.find do |action|
            action.credential_hash == entry[:credential_hash] && action.id_check_min_age >= rule.fetch("min_age")
          end
          payload[:id_check_coverage] = IdEvidence.coverage_json(proof) if proof
        end
        denial = latest_denials_by_credential[[ticket.id, entry.fetch(:credential_hash)]]
        payload[:last_id_denial] = IdEvidence.denial_json(denial) if denial
        entry.merge(payload)
      end
    end

    def age_coverage_by_ticket
      @age_coverage_by_ticket ||= begin
        day = event.occupancy_day_for(@generated_at)
        IdEvidence.chronological_coverage(event, at: @generated_at, live: true).where(id_check_service_day: day)
          .order(id_check_min_age: :desc, occurred_at: :desc, id: :desc).group_by(&:ticket_id)
      end
    end

    def latest_denials_by_credential
      @latest_denials_by_credential ||= IdEvidence.denials(event)
        .select("DISTINCT ON (ticket_id, credential_hash) admission_actions.*")
        .order(:ticket_id, :credential_hash, occurred_at: :desc, id: :desc)
        .index_by { |action| [action.ticket_id, action.credential_hash] }
    end

    def prior_credential_hashes(ticket)
      current = ticket.scan_credential_version
      oldest = [1, current - PRIOR_CREDENTIAL_LIMIT].max
      (oldest...current).reverse_each.map do |version|
        Digest::SHA256.hexdigest(TicketCredential.scan(ticket, version: version))
      end
    end

    def reversed_admissions_by_ticket
      @reversed_admissions_by_ticket ||= event.admission_actions.kind_reverse.result_accepted
        .joins(<<~SQL.squish)
          INNER JOIN admission_actions reversed_admissions
          ON reversed_admissions.id = admission_actions.reverses_action_id
          AND reversed_admissions.ticket_id = admission_actions.ticket_id
        SQL
        .where(reversed_admissions: { event_id: event.id, kind: AdmissionAction.kinds.fetch("admit"),
          result: AdmissionAction.results.fetch("accepted") })
        .pluck(:ticket_id, "reversed_admissions.action_uuid")
        .group_by(&:first).transform_values { |entries| entries.map(&:last).uniq.sort }
    end

    def admission_state(ticket)
      reason = ticket.admission_block_reason(payment_mode: payment_mode)
      return "valid" if reason.nil?
      return "admitted" if reason == "not_admissible" && ticket.checked_in?
      return "invalid" if reason == "not_admissible" || reason == "event_unavailable"

      reason
    end

    def event_payload
      base = {
        id: event.id,
        title: event.title,
        status: event.status,
        venue_name: event.venue_name,
        starts_at: event.starts_at&.iso8601(6),
        ends_at: event.ends_at&.iso8601(6),
        timezone: event.timezone,
        doors_open_at: event.doors_open_at&.iso8601(6),
        service_day: event.occupancy_day_for(@generated_at).iso8601,
        service_day_ends_at: IdEvidence.service_day_ends_at(event, @generated_at).iso8601(6)
      }
      if (window = event.single_session_occupancy_window)
        base.merge!(
          single_session_service_day: event.occupancy_day_for(window.begin).iso8601,
          single_session_service_day_starts_at: window.begin.iso8601(6),
          single_session_service_day_ends_at: (window.end + Rational(1, 1_000_000)).iso8601(6)
        )
      end
      return base unless event.re_entry_enabled?

      base.merge(
        re_entry_mode: event.re_entry_mode,
        re_entry_max_count: event.re_entry_max_count,
        re_entry_cutoff_time: event.re_entry_cutoff_time,
        re_entry_cooldown_minutes: event.re_entry_cooldown_minutes,
        re_entry_rollover_hour: event.re_entry_rollover_hour
      )
    end

    # The payment mode decides whether test-card tickets admit people, so a
    # mode switch yields a new manifest version and scanners re-download it.
    def source_payload(tickets)
      { schema_version: SCHEMA_VERSION, **age_rule_markers, sponsor_marker_format: SPONSOR_MARKER_FORMAT,
        event: event_payload, payment_mode: payment_mode, tickets: tickets }
    end

    def age_rule_markers
      { age_rule_format: IdEvidence::FORMAT, age_rule_revision: event.age_rule_version }
    end

    def payment_mode
      @payment_mode ||= SiteSetting.instance.payment_mode
    end

    def digest_for(value)
      Digest::SHA256.hexdigest(self.class.canonical_json(value))
    end

    def manifest_expiration(generated_at)
      event_limit = (event.ends_at || event.starts_at)&.+(EVENT_GRACE)
      expiration = [generated_at + MAX_LIFETIME, event_limit].compact.min
      raise ManifestError, "The event admission window has ended" unless expiration > generated_at

      expiration
    end
  end
end

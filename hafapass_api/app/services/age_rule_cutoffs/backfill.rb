# frozen_string_literal: true

module AgeRuleCutoffs
  # Bounded, resumable backfill that seeds `age_rule_cutoffs` with the first
  # compatible deploy's effective rules. It uses the exact same lock prefix as
  # a locked edit (organization FOR KEY SHARE -> sorted admission night and
  # referencing pass selling events FOR NO KEY UPDATE via
  # Passes::Locking.lock_events! -> direct and referencing pass ticket types),
  # rechecks pass links under the event locks, and retries the whole
  # transaction through Passes::Locking.with_lock_retry when the referencing
  # event set grows.
  #
  # Idempotency:
  #   The unique `(admission_event_id, selling_ticket_type_id, revision)` key
  #   lets the job treat already-stamped pairs as done. A newer locked edit
  #   that has already written a row with the current revision wins, and the
  #   backfill leaves that row alone.
  #
  # Resumability:
  #   Progress is anchored to the last admission event id processed. The job
  #   accepts `starting_after` and returns the highest id processed so the
  #   next tick can continue. Batches are capped at `batch_size` admission
  #   events to keep each outer transaction short.
  class Backfill
    DEFAULT_BATCH = 25
    MAX_BATCH_SIZE = 200
    PROVENANCE_UNKNOWN = "preexisting_unknown"
    PROVENANCE_HISTORICAL = "historical_evidence"

    Progress = Struct.new(:processed_event_ids, :written_rows, :last_event_id, :scanned_count, keyword_init: true)

    def self.run!(organization:, starting_after: 0, batch_size: DEFAULT_BATCH, historical_evidence: {})
      new(organization: organization, starting_after: starting_after,
        batch_size: batch_size, historical_evidence: historical_evidence).call
    end

    def initialize(organization:, starting_after:, batch_size:, historical_evidence:)
      @organization = organization
      @starting_after = Integer(starting_after || 0)
      @batch_size = Integer(batch_size || DEFAULT_BATCH).clamp(1, MAX_BATCH_SIZE)
      @historical_evidence = historical_evidence.is_a?(Hash) ? historical_evidence : {}
    end

    def call
      processed_ids = []
      total_written = 0
      last_id = @starting_after
      # Pagination advances the cursor across every scanned event in the
      # batch, including drafts and deleted events we deliberately skip, so
      # a batch containing a draft never halts the job before higher-ID
      # published events (Neon B3 / Sonnet S-D).
      batch_ids = admission_event_ids_batch
      batch_ids.each do |event_id|
        last_id = [last_id, event_id].max
        Passes::Locking.with_lock_retry do
          ActiveRecord::Base.transaction do
            @organization.lock!("FOR KEY SHARE")
            admission_event = @organization.events.where(id: event_id).first
            next unless admission_event
            # Drafts have never been published, so no in-the-wild sale needs
            # its sale-time classified against this event. Skip them so a
            # later draft delete does not trip over `restrict_with_error`.
            next unless admission_event.ever_published?

            # Rank 2 (sorted): admission event + every pass selling event that
            # references it. Rechecked under the lock.
            pass_selling_event_ids = PackFence.pass_selling_event_ids_for(admission_event.id)
            events_to_lock = @organization.events.where(id: [admission_event.id, *pass_selling_event_ids]).to_a
            locked_events = Passes::Locking.lock_events!(events_to_lock)
            rechecked_pass_ids = PackFence.pass_selling_event_ids_for(admission_event.id)
            if (rechecked_pass_ids - locked_events.map(&:id)).any?
              raise Passes::Locking::LockSetChanged, "Pass selling events referencing this night changed during backfill"
            end

            admission_event = locked_events.find { |ev| ev.id == admission_event.id } || admission_event

            # Rank 5: direct and referencing pass ticket types, sorted by id.
            affected_ticket_type_ids = PackFence.affected_ticket_type_ids_for(admission_event.id).sort
            TicketType.where(id: affected_ticket_type_ids).order(:id).lock.load

            total_written += seed_pair_rows!(admission_event, affected_ticket_type_ids)
            processed_ids << admission_event.id
          end
        end
      end

      Progress.new(processed_event_ids: processed_ids, written_rows: total_written,
        last_event_id: last_id, scanned_count: batch_ids.size)
    end

    private

    def admission_event_ids_batch
      @organization.events.where("id > ?", @starting_after).order(:id).limit(@batch_size).pluck(:id)
    end

    # Writes one baseline row per affected pair that does not already have a
    # cutoff at the event's current revision. A newer locked edit always wins
    # because the unique (event, type, revision) index guards it.
    def seed_pair_rows!(admission_event, selling_ticket_type_ids)
      current_min_age = AgeRuleCutoffs.min_age_for_enum(admission_event.age_restriction_before_type_cast)
      return 0 if selling_ticket_type_ids.empty?

      existing_type_ids = AgeRuleCutoff
        .where(admission_event_id: admission_event.id,
          selling_ticket_type_id: selling_ticket_type_ids,
          revision: admission_event.age_rule_version)
        .pluck(:selling_ticket_type_id)
        .to_set

      written = 0
      selling_ticket_type_ids.each do |ticket_type_id|
        next if existing_type_ids.include?(ticket_type_id)

        evidence = valid_evidence_for(admission_event.id, ticket_type_id, current_min_age)
        if evidence
          AgeRuleCutoff.create!(
            admission_event_id: admission_event.id,
            selling_ticket_type_id: ticket_type_id,
            revision: admission_event.age_rule_version,
            previous_min_age: evidence.fetch(:previous_min_age),
            current_min_age: current_min_age,
            provenance: PROVENANCE_HISTORICAL,
            effective_at: evidence.fetch(:effective_at),
            observed_at: Time.current
          )
          written += 1
        elsif current_min_age.positive?
          # No reliable effective instant and the event is already restricted:
          # the restricted baseline is preserved as ambiguous. An all-ages
          # event needs no baseline row.
          AgeRuleCutoff.create!(
            admission_event_id: admission_event.id,
            selling_ticket_type_id: ticket_type_id,
            revision: admission_event.age_rule_version,
            previous_min_age: current_min_age,
            current_min_age: current_min_age,
            provenance: PROVENANCE_UNKNOWN,
            effective_at: nil,
            observed_at: Time.current
          )
          written += 1
        end
      end
      written
    end

    # Historical evidence is only usable when it supplies a valid past
    # effective instant AND an exact previous_min_age (0, 18 or 21) that
    # differs from the current rule. Anything malformed, lossy or
    # future-dated falls back to the preexisting_unknown baseline so a bad
    # hint neither crashes the batch nor falsely proves an all-ages window.
    def valid_evidence_for(admission_event_id, ticket_type_id, current_min_age)
      row = evidence_for(admission_event_id, ticket_type_id)
      return nil unless row && row[:effective_at]

      previous_min_age = exact_min_age(row[:previous_min_age])
      return nil if previous_min_age.nil? || previous_min_age == current_min_age

      { effective_at: row[:effective_at], previous_min_age: previous_min_age }
    end

    def exact_min_age(value)
      number = case value
      when Integer then value
      when String then Integer(value, 10, exception: false) if value.match?(/\A\d+\z/)
      end
      [0, 18, 21].include?(number) ? number : nil
    end

    def parse_effective_at(value)
      time = case value
      when String then Time.iso8601(value)
      when Time, ActiveSupport::TimeWithZone then value
      end
      time if time && time <= Time.current
    rescue ArgumentError, TypeError
      nil
    end

    def evidence_for(admission_event_id, ticket_type_id)
      row = @historical_evidence[[admission_event_id, ticket_type_id]] ||
        @historical_evidence["#{admission_event_id}:#{ticket_type_id}"]
      return nil unless row.is_a?(Hash)

      effective_at = row[:effective_at] || row["effective_at"]
      return nil unless effective_at

      {
        previous_min_age: row.key?(:previous_min_age) ? row[:previous_min_age] : row["previous_min_age"],
        effective_at: parse_effective_at(effective_at)
      }
    end
  end
end

# frozen_string_literal: true

module MessageDeliveries
  class FinalizationBackfill
    DEFAULT_BATCH_SIZE = 100
    DEFAULT_MAX_ROWS = 1_000

    def self.call(after_id: 0, batch_size: DEFAULT_BATCH_SIZE, max_rows: DEFAULT_MAX_ROWS,
      now: Time.current, dry_run: false)
      new(after_id: after_id, batch_size: batch_size, max_rows: max_rows, now: now, dry_run: dry_run).call
    end

    def initialize(after_id:, batch_size:, max_rows:, now:, dry_run:)
      @after_id = Integer(after_id)
      @batch_size = Integer(batch_size)
      @max_rows = Integer(max_rows)
      @now = now
      @dry_run = dry_run == true
      raise ArgumentError, "batch_size must be positive" unless @batch_size.positive?
      raise ArgumentError, "max_rows must be positive" unless @max_rows.positive?
    end

    def call
      cursor = @after_id
      examined = 0
      finalized = 0
      skipped = 0
      exhausted = false

      while examined < @max_rows
        limit = [@batch_size, @max_rows - examined].min
        ids = candidate_scope.where("id > ?", cursor).order(:id).limit(limit).pluck(:id)
        if ids.empty?
          exhausted = true
          break
        end

        cursor = ids.last
        examined += ids.size

        ids.each do |id|
          if process_candidate(id)
            finalized += 1
          else
            skipped += 1
          end
        end

        if ids.size < limit
          exhausted = true
          break
        end
      end

      exhausted = !candidate_scope.where("id > ?", cursor).exists? unless exhausted
      { examined: examined, finalized: finalized, skipped: skipped, last_id: cursor, exhausted: exhausted }
    end

    private

    def candidate_scope
      terminal_statuses = MessageDelivery.statuses
        .slice("sent", "delivered", "bounced", "complained", "suppressed", "cancelled")
        .values
      failed_status = MessageDelivery.statuses.fetch("failed")

      MessageDelivery
        .where(content_finalized_at: nil)
        .where(
          "status IN (?) OR (status = ? AND ((provider_id IS NOT NULL AND provider_id !~ '^[[:space:]]*$') " \
          "OR content_replay_blocked_at IS NOT NULL OR template = ?))",
          terminal_statuses, failed_status, PrivacyRequest::GUEST_CHALLENGE_TEMPLATE
        )
        .where("send_lease_expires_at IS NULL OR send_lease_expires_at <= ?", @now)
        .where(provider_outcome_unknown: false)
        .where.not(
          "provider = 'resend' AND (provider_id IS NULL OR provider_id ~ '^[[:space:]]*$') " \
          "AND provider_attempted_at IS NULL AND attempts > 0"
        )
    end

    def process_candidate(id)
      if @dry_run
        delivery = MessageDelivery.find_by(id: id)
        return false unless delivery && delivery.content_finalized_at.nil?

        return delivery.eligible_for_content_finalization?(now: @now)
      end

      MessageDelivery.transaction do
        delivery = MessageDelivery.where(id: id).lock("FOR UPDATE SKIP LOCKED").first
        next false unless delivery && delivery.content_finalized_at.nil?
        next false unless delivery.eligible_for_content_finalization?(now: @now)

        delivery.update!(content_finalized_at: delivery.historical_finalization_timestamp(now: @now))
        true
      end
    end
  end
end

# frozen_string_literal: true

module MessageDeliveries
  class FinalizationBackfill
    DEFAULT_BATCH_SIZE = 100
    DEFAULT_MAX_ROWS = 1_000
    DEFAULT_MAX_SCAN = 50_000

    def self.call(after_id: 0, batch_size: DEFAULT_BATCH_SIZE, max_rows: DEFAULT_MAX_ROWS,
      max_scan: nil, now: Time.current, dry_run: false)
      new(after_id: after_id, batch_size: batch_size, max_rows: max_rows, max_scan: max_scan,
        now: now, dry_run: dry_run).call
    end

    def initialize(after_id:, batch_size:, max_rows:, max_scan:, now:, dry_run:)
      @after_id = Integer(after_id)
      @batch_size = Integer(batch_size)
      @max_rows = Integer(max_rows)
      @max_scan = max_scan.nil? ? [@max_rows * 50, DEFAULT_MAX_SCAN].max : Integer(max_scan)
      @now = now
      @dry_run = dry_run == true
      raise ArgumentError, "batch_size must be positive" unless @batch_size.positive?
      raise ArgumentError, "max_rows must be positive" unless @max_rows.positive?
      raise ArgumentError, "max_scan must be positive" unless @max_scan.positive?
    end

    def call
      cursor = @after_id
      examined = 0
      finalized = 0
      skipped = 0
      errors = 0
      exhausted = false
      @projected = {}

      while finalized < @max_rows && examined < @max_scan
        limit = [@batch_size, @max_scan - examined].min
        ids = candidate_scope.where("id > ?", cursor).order(:id).limit(limit).pluck(:id)
        if ids.empty?
          exhausted = true
          break
        end

        ids.each do |id|
          cursor = id
          examined += 1
          case process_candidate(id)
          when :finalized
            finalized += 1
          when :error
            errors += 1
          else
            skipped += 1
          end

          break if finalized >= @max_rows || examined >= @max_scan
        end

        if finalized < @max_rows && examined < @max_scan && ids.size < limit
          exhausted = true
          break
        end
      end

      exhausted = !candidate_scope.where("id > ?", cursor).exists? unless exhausted
      result = { examined: examined, finalized: finalized, skipped: skipped, errors: errors, last_id: cursor,
        exhausted: exhausted }
      # Dry run only: the historical stamps a live run would write, by delivery ID.
      result[:projected] = @projected if @dry_run
      result
    end

    private

    def candidate_scope
      terminal_statuses = MessageDelivery.statuses
        .slice("sent", "delivered", "bounced", "complained", "suppressed", "cancelled")
        .values
      failed_status = MessageDelivery.statuses.fetch("failed")
      cancelled_status = MessageDelivery.statuses.fetch("cancelled")
      campaign_cancelled_status = CommunicationCampaign.statuses.fetch("cancelled")

      MessageDelivery
        .where(content_finalized_at: nil)
        .where(
          "status IN (?) OR (status = ? AND ((provider_id IS NOT NULL AND provider_id !~ '^[[:space:]]*$') " \
          "OR content_replay_blocked_at IS NOT NULL OR template = ?))",
          terminal_statuses, failed_status, PrivacyRequest::GUEST_CHALLENGE_TEMPLATE
        )
        .where("send_lease_expires_at IS NULL OR send_lease_expires_at <= ?", @now)
        .where("replay_requested_at IS NULL OR replay_requested_at <= ?", @now - MessageDelivery::REPLAY_COOLDOWN)
        .without_unconfirmed_provider_result
        .where(
          "NOT (template = 'communication_campaign' AND status = ? AND last_error IS NOT DISTINCT FROM ? " \
          "AND content_replay_blocked_at IS NULL AND content_replay_block_reason IS NULL " \
          "AND communication_campaign_id IS NOT NULL " \
          "AND EXISTS (SELECT 1 FROM communication_campaigns cc " \
          "WHERE cc.id = message_deliveries.communication_campaign_id AND cc.status <> ?))",
          cancelled_status, CommunicationCampaign::DELIVERY_AUTHORIZATION_ERROR, campaign_cancelled_status
        )
    end

    def process_candidate(id)
      if @dry_run
        delivery = MessageDelivery.find_by(id: id)
        return :skipped unless delivery && delivery.content_finalized_at.nil?

        return :skipped unless delivery.eligible_for_content_finalization?(now: @now)

        @projected[delivery.id] = delivery.historical_finalization_timestamp(now: @now)
        return :finalized
      end

      MessageDelivery.transaction do
        delivery = MessageDelivery.where(id: id).lock("FOR UPDATE SKIP LOCKED").first
        next :skipped unless delivery && delivery.content_finalized_at.nil?
        next :skipped unless delivery.eligible_for_content_finalization?(now: @now)

        # A stamp is permanent, so an admin disabling retention mid-run stops
        # the next write rather than counting as a row error. The read bypasses
        # the query cache so a disable committed on another connection is seen.
        ActiveRecord::Base.uncached { DataRetention.ensure_destructive_enabled! }
        delivery.update!(content_finalized_at: delivery.historical_finalization_timestamp(now: @now))
        :finalized
      end
    rescue DataRetention::DestructiveDisabled
      raise
    rescue StandardError => error
      Rails.logger.warn("[MessageDeliveries::FinalizationBackfill] row_error error_class=#{error.class.name}")
      :error
    end
  end
end

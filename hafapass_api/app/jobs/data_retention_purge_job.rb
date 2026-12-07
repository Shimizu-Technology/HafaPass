# frozen_string_literal: true

class DataRetentionPurgeJob < ApplicationJob
  queue_as :low
  limits_concurrency to: 1, key: ->(*_args) { "all" }, duration: 1.hour, group: name

  # Never log identifiers or record contents. Configuration is deliberately
  # conservative: only rules with safe, tested disposal paths run here.
  RUNNABLE = %w[orders payouts organizer_tax_informations audit_logs message_deliveries
    tickets registration_responses ticket_transfers guest_list_entries support_notes admission_actions
    admission_manifests event_scanner_invite_links message_provider_events privacy_requests marketing_unsubscribes
    waiver_acceptances waiver_signing_links roster_participants
    payments refunds disputes
    payment_events fee_components fee_changes fee_change_notices reconciliation_exceptions
    card_present_payment_attempts webhook_events].freeze
  # Durable (Postgres-backed) resume point for the legacy finalization backfill.
  # It holds only a delivery row ID; an expired cursor just restarts a pass.
  FINALIZATION_BACKFILL_CURSOR = "message_deliveries/finalization_backfill/after_id"
  FINALIZATION_BACKFILL_CURSOR_TTL = 30.days
  FINALIZATION_BACKFILL_MAX_SCAN = MessageDeliveries::FinalizationBackfill::DEFAULT_MAX_SCAN

  def perform(at: Time.current)
    dry_run = DataRetention.dry_run?
    counts = Hash.new(0)
    RUNNABLE.each do |table|
      rule = DataRetention.schedule.fetch(table)
      cutoff = DataRetention.cutoff(rule.fetch("period"), at: at)
      next unless cutoff

      model = table.classify.constantize
      relation = model.where(rule.fetch("trigger") => ...cutoff)
      relation = relation.where(retention_anonymized_at: nil) if model.column_names.include?("retention_anonymized_at")
      relation.in_batches(of: DataRetention::BATCH_SIZE) do |batch|
        dry_run = DataRetention.dry_run?
        batch.each do |record|
          next if RetentionGuard.protected?(record)
          next if record.is_a?(Order) && record.tickets.exists? && event_active_at?(record.event, at)
          next if record.is_a?(Ticket) && ticket_active_at?(record, at)
          next if record.is_a?(RosterParticipant) && event_active_at?(record.event, at)
          next if unfinished_privacy_request?(record, at: at)
          next if active_or_pending_delivery?(record, at: at)
          related_order = record.order if record.respond_to?(:order)
          related_order ||= record.payment&.order if record.respond_to?(:payment)
          related_order ||= record.payment_event&.payment&.order if record.respond_to?(:payment_event)
          related_order ||= record.ticket&.order if record.respond_to?(:ticket)
          if related_order.nil? && record.respond_to?(:message_delivery)
            delivery = record.message_delivery
            related_order = delivery&.order || delivery&.ticket&.order
          end
          next if related_order && RetentionGuard.protected?(related_order)
          next if record.is_a?(Payout) && !record.status_paid?
          next if record.is_a?(OrganizerTaxInformation) && Payout.where(organization_id: record.organization_id)
            .where("paid_at >= ? OR paid_at IS NULL", cutoff).exists?

          if dry_run
            counts[table] += 1
            next
          end

          written = false
          LegalHold.with_retention_lock do
            if record.is_a?(Order)
              written = DataRetention.anonymize!(record)
              next
            end
            with_ranked_record_lock(record) do
              next if unfinished_privacy_request?(record, at: at)
              next if active_or_pending_delivery?(record, at: at)

              if RetentionGuard.protected?(record)
                Rails.logger.info("[DataRetention] skipped protected #{table} record")
                next
              end
              result = case rule.fetch("action")
              when "delete"
                DataRetention.ensure_destructive_enabled!
                record.destroy!
                true
              when "anonymize" then DataRetention.anonymize!(record)
              end
              written = result != false
            end
          end
          counts[table] += 1 if written
        end
      end
    end
    pending_cutoff = DataRetention.cutoff("90_days", at: at)
    Order.where(status: [:pending, :expired]).where("COALESCE(expired_at, expires_at, created_at) < ?", pending_cutoff)
      .in_batches(of: DataRetention::BATCH_SIZE) do |batch|
        dry_run = DataRetention.dry_run?
        batch.each do |order|
          if dry_run
            counts["abandoned_orders"] += 1 if DataRetention.pending_order_purgeable?(order)
          else
            counts["abandoned_orders"] += 1 if DataRetention.delete_pending_order!(order)
          end
        end
      end
    unissued_cutoff = DataRetention.cutoff(DataRetention::UNISSUED_ATTENDEE_GRACE, at: at)
    Order.where(status: DataRetention::UNISSUED_TERMINAL_STATUSES).where(updated_at: ...unissued_cutoff)
      .where.not(id: Ticket.select(:order_id))
      .where(id: OrderItem.where("metadata ? 'attendees'").select(:order_id))
      .in_batches(of: DataRetention::BATCH_SIZE) do |batch|
        batch.each do |order|
          next if RetentionGuard.protected?(order)

          if DataRetention.dry_run?
            counts["unissued_attendee_details"] += 1
          elsif DataRetention.scrub_unissued_attendee_details!(order)
            counts["unissued_attendee_details"] += 1
          end
        end
      end
    # Settlement evidence and its fallback use wall time. The caller's +at+ is
    # only the purge cutoff, so a past +at+ never backdates a permanent stamp.
    backfill_result = backfill_delivery_finalizations(now: Time.current, counts: counts)
    purge_finalized_delivery_content(at: at, counts: counts, projected: backfill_result.fetch(:projected, {}))
    Rails.logger.info("[DataRetention] dry_run=#{DataRetention.dry_run?} counts=#{counts.sort.to_h.to_json}")
    counts
  end

  private

  # Resumes from the persisted cursor so low-ID rows that are always skipped
  # cannot use up every run's scan allowance. A pass that reaches the end
  # clears the cursor, so the next run rescans rows skipped only temporarily.
  # The clear applies only while the cursor still holds the value this run
  # read, so an overlapping run's newer progress survives.
  def backfill_delivery_finalizations(now:, counts:)
    dry_run = DataRetention.dry_run?
    cursor_store = Operations::PostgresThrottleStore.new
    after_id = cursor_store.read(FINALIZATION_BACKFILL_CURSOR)
    result = MessageDeliveries::FinalizationBackfill.call(
      after_id: after_id.to_i, max_scan: FINALIZATION_BACKFILL_MAX_SCAN, now: now, dry_run: dry_run
    )
    unless dry_run
      if result[:exhausted]
        cursor_store.expire_if_unchanged(FINALIZATION_BACKFILL_CURSOR, after_id) unless after_id.nil?
      else
        cursor_store.write(FINALIZATION_BACKFILL_CURSOR, result[:last_id], expires_in: FINALIZATION_BACKFILL_CURSOR_TTL)
      end
    end
    counts["message_delivery_finalizations"] += result[:finalized] if result[:finalized].positive?
    counts["message_delivery_finalization_errors"] += result[:errors] if result[:errors].positive?
    result
  end

  def purge_finalized_delivery_content(at:, counts:, projected: {})
    cutoff = DataRetention.delivery_content_purge_cutoff(at: at)
    return unless cutoff

    last_finalized_at = nil
    last_id = nil
    loop do
      scope = MessageDelivery.content_purge_candidates(cutoff)
      if last_finalized_at && last_id
        scope = scope.where("(content_finalized_at, id) > (?, ?)", last_finalized_at, last_id)
      end
      batch = scope.order(content_finalized_at: :asc, id: :asc).limit(DataRetention::BATCH_SIZE).to_a
      break if batch.empty?

      dry_run = DataRetention.dry_run?
      batch.each do |delivery|
        begin
          next unless DataRetention.delivery_content_purge_eligible?(delivery, at: at, cutoff: cutoff)

          if dry_run
            counts["message_delivery_content_purges"] += 1
            next
          end

          if DataRetention.purge_delivery_content!(delivery, at: at, skip_locked: true)
            counts["message_delivery_content_purges"] += 1
          end
        rescue DataRetention::DestructiveDisabled
          raise
        rescue StandardError => error
          counts["message_delivery_content_purge_errors"] += 1
          Rails.logger.warn("[DataRetention] message_delivery_content_purge_error error_class=#{error.class.name}")
        end
      end

      last_finalized_at = batch.last.content_finalized_at
      last_id = batch.last.id
      break if batch.size < DataRetention::BATCH_SIZE
    end
    preview_projected_delivery_content_purges(projected, at: at, cutoff: cutoff, counts: counts) if DataRetention.dry_run?
  end

  # Dry run: a live run would stamp these backfill rows and could purge them
  # in the same run. Apply each projected stamp in memory only (never saved)
  # and run the same purge guards, including legal holds. A row due for the
  # earlier seven-year anonymization pass is skipped: live, that pass stamps
  # finalization at the current time, which keeps it out of this window.
  def preview_projected_delivery_content_purges(projected, at:, cutoff:, counts:)
    rule = DataRetention.schedule.fetch("message_deliveries")
    anonymization_cutoff = DataRetention.cutoff(rule.fetch("period"), at: at)
    projected.each_slice(DataRetention::BATCH_SIZE) do |slice|
      stamps = slice.to_h
      MessageDelivery.where(id: stamps.keys, content_finalized_at: nil).find_each do |delivery|
        if anonymization_cutoff && delivery.retention_anonymized_at.nil? &&
            delivery.public_send(rule.fetch("trigger")) < anonymization_cutoff
          next
        end

        delivery.content_finalized_at = stamps.fetch(delivery.id)
        if DataRetention.delivery_content_purge_eligible?(delivery, at: at, cutoff: cutoff)
          counts["message_delivery_content_purges"] += 1
        end
      rescue StandardError => error
        counts["message_delivery_content_purge_errors"] += 1
        Rails.logger.warn("[DataRetention] message_delivery_content_purge_error error_class=#{error.class.name}")
      end
    end
  end

  def unfinished_privacy_request?(record, at: Time.current)
    DataRetention.unfinished_privacy_request?(record, at: at)
  end

  def active_or_pending_delivery?(record, at: Time.current)
    DataRetention.active_or_pending_delivery?(record, at: at)
  end

  def event_active_at?(event, at)
    return false unless event

    event.starts_at&.after?(at) || event.effective_ends_at&.after?(at)
  end

  def ticket_active_at?(ticket, at)
    return true if event_active_at?(ticket.event, at)
    return true if ticket.pass_child? && event_active_at?(ticket.order&.event, at)

    false
  end

  def with_ranked_record_lock(record, &block)
    if record.is_a?(Payout) || record.is_a?(RosterParticipant)
      record.organization.with_lock("FOR NO KEY UPDATE") do
        record.event.with_lock("FOR NO KEY UPDATE") { record.with_lock(&block) }
      end
    elsif record.is_a?(MessageProviderEvent) && record.message_delivery
      record.message_delivery.with_lock { record.with_lock(&block) }
    else
      record.with_lock(&block)
    end
  end
end

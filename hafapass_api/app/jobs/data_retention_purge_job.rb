# frozen_string_literal: true

class DataRetentionPurgeJob < ApplicationJob
  queue_as :low

  # Never log identifiers or record contents. Configuration is deliberately
  # conservative: only rules with safe, tested disposal paths run here.
  RUNNABLE = %w[orders payouts organizer_tax_informations audit_logs message_deliveries
    tickets registration_responses ticket_transfers guest_list_entries support_notes admission_actions
    admission_manifests event_scanner_invite_links message_provider_events privacy_requests marketing_unsubscribes
    waiver_acceptances waiver_signing_links roster_participants
    payments refunds disputes
    payment_events fee_components fee_changes fee_change_notices reconciliation_exceptions
    card_present_payment_attempts webhook_events].freeze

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
    Rails.logger.info("[DataRetention] dry_run=#{DataRetention.dry_run?} counts=#{counts.sort.to_h.to_json}")
    counts
  end

  private

  def unfinished_privacy_request?(record, at: Time.current)
    return false unless record.is_a?(PrivacyRequest)
    if record.executed_at.nil?
      return !record.abandoned_guest_challenge?(at: at)
    end
    return true if record.unresolved_external_cleanup? || record.external_cleanup_lease_active?

    result = record.result
    return false unless result.is_a?(Hash)

    %w[confirmation_handoff_pending confirmation_cleanup_pending execution_audit_pending]
      .any? { |marker| result[marker] == true }
  end

  def active_or_pending_delivery?(record, at: Time.current)
    return false unless record.is_a?(MessageDelivery)
    return true if record.delayed?
    return record.queued? unless record.template == PrivacyRequest::GUEST_CHALLENGE_TEMPLATE

    eligibility_time = [at, Time.current].min
    return true if record.active_send_lease?(eligibility_time) || record.privacy_request&.live_guest_challenge?(at: at)
    return false unless record.queued?
    return true if record.provider_id.present?
    return false if record.send_lease_expires_at.present? || record.attempts.positive?

    record.created_at > eligibility_time - PrivacyRequest::GUEST_CHALLENGE_LIFETIME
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

# frozen_string_literal: true

require "securerandom"

module RosterImports
  # Executes a persisted RosterCommitRun item by item in short, fenced per-row
  # transactions so the event lock is held only for milliseconds per participant
  # and concurrent paid checkouts continue without stalling.
  #
  # Fencing guarantee: every per-row write and finalization re-acquires the
  # RosterCommitRun row FOR UPDATE and asserts (lease_token, lease_epoch,
  # lease_expires_at > now). A stale worker whose lease expired while waiting
  # on a lock aborts without writing any unit, progress, or finalization.
  class CommitWorker
    class StaleLeaseError < StandardError; end

    def self.call(**)
      new(**).call
    end

    def initialize(run_id:, lease_duration: Config::COMMIT_LEASE_DURATION, clock: -> { Time.current },
      before_item_lock: nil, max_items: nil)
      @run_id = run_id
      @lease_duration = lease_duration
      @clock = clock
      @before_item_lock = before_item_lock
      @max_items = max_items
    end

    def call
      claim = claim_lease!
      return claim[:status] unless claim[:claimed]

      lease_token = claim[:lease_token]
      lease_epoch = claim[:lease_epoch]
      lock_durations_ms = []
      lock_retries = 0
      processed_in_call = 0

      pending_item_ids = RosterCommitRunItem.where(roster_commit_run_id: run_id, status: "pending")
        .order(:row_number).pluck(:id)

      pending_item_ids.each do |item_id|
        break if max_items && processed_in_call >= max_items

        before_item_lock&.call(item_id, lease_token, lease_epoch)
        step = process_single_item!(
          item_id: item_id,
          lease_token: lease_token,
          lease_epoch: lease_epoch,
          lock_durations_ms: lock_durations_ms
        )
        lock_retries += step[:retries]
        processed_in_call += 1

        return step[:stop_status] if step[:stop]
      end

      finalize_run!(
        lease_token: lease_token,
        lease_epoch: lease_epoch,
        lock_durations_ms: lock_durations_ms,
        lock_retries: lock_retries
      )
    rescue StaleLeaseError
      :stale_lease
    end

    private

    attr_reader :run_id, :lease_duration, :clock, :before_item_lock, :max_items

    def claim_lease!
      ActiveRecord::Base.transaction do
        run = RosterCommitRun.lock("FOR UPDATE").find_by(id: run_id)
        return { claimed: false, status: :not_found } unless run
        return { claimed: false, status: run.status.to_sym } if run.terminal? || run.paused?

        now = clock.call
        if run.status == "running" && run.lease_expires_at.present? && run.lease_expires_at > now
          return { claimed: false, status: :already_leased }
        end

        token = SecureRandom.hex(32)
        next_epoch = run.lease_epoch + 1
        run.update!(
          status: "running",
          started_at: run.started_at || now,
          lease_token: token,
          lease_epoch: next_epoch,
          lease_expires_at: now + lease_duration,
          last_heartbeat_at: now
        )

        { claimed: true, lease_token: token, lease_epoch: next_epoch }
      end
    end

    def process_single_item!(item_id:, lease_token:, lease_epoch:, lock_durations_ms:)
      retries = 0
      stop = false
      stop_status = nil

      Passes::Locking.with_lock_retry do
        lock_start = nil
        begin
          Order.transaction do
            run_snapshot = RosterCommitRun.select(:id, :initiated_by_id, :organization_id, :event_id).find(run_id)
            # docs/LOCKING.md Rank 0 -> 1 -> 2 -> 2.5 -> 3+
            locked_actor = User.lock("FOR NO KEY UPDATE").find(run_snapshot.initiated_by_id)
            locked_org = Organization.lock("FOR NO KEY UPDATE").find(run_snapshot.organization_id)
            lock_start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
            locked_event = Event.lock("FOR NO KEY UPDATE").find(run_snapshot.event_id)

            run = RosterCommitRun.lock("FOR UPDATE").find(run_id)
            now = clock.call
            unless run.lease_valid?(token: lease_token, epoch: lease_epoch, at: now)
              raise StaleLeaseError, "Commit worker lease expired or was superseded"
            end

            item = RosterCommitRunItem.lock("FOR UPDATE").find_by(id: item_id, roster_commit_run_id: run.id)
            next if item.nil? || item.status != "pending"

            config = RosterEventConfiguration.lock("FOR SHARE").find(run.roster_event_configuration_id)
            preview = run.roster_import_preview_id ? RosterImportPreview.lock("FOR SHARE").find_by(id: run.roster_import_preview_id) : nil

            unless Authorization.can_issue?(user: locked_actor, organization: locked_org, event: locked_event, at: now)
              fail_run!(run, code: "staff_revoked", message: "Initiating staff no longer has roster issuance authority.", at: now)
              stop = true
              stop_status = :failed
              next
            end

            if config.paused?
              pause_run!(run, status: "paused_operator", reason: config.pause_reason || "configuration_paused", at: now)
              stop = true
              stop_status = :paused_operator
              next
            end

            event_end = Config.event_end_anchor(locked_event)
            if config.cutoff_passed?(at: now) || preview.nil? || !preview.active?(at: now, event_end: event_end) ||
                run.expired_by_lifetime_or_cutoff?(at: now, config: config, event: locked_event)
              expire_run!(run, code: "issuance_cutoff_or_preview_expired",
                message: "Issuance cutoff passed, run lifetime elapsed, or staged preview expired before run completed.", at: now)
              stop = true
              stop_status = :expired
              next
            end

            if EventWaiver.where(event_id: locked_event.id, active: true, required: true).any? { |w| w.applies_to_ticket_type?(config.ticket_type_id) }
              item.update!(status: "failed", reason_code: "conflicting_required_waiver", processed_at: now)
              fail_run!(run, code: "conflicting_required_waiver",
                message: "An active required waiver applies to the reserved participant roster ticket type.", at: now)
              stop = true
              stop_status = :failed
              next
            end

            staged_row = item.roster_import_row
            if staged_row.nil? || staged_row.outcome != "ready"
              item.update!(status: "skipped", reason_code: "staged_row_unavailable", processed_at: now)
              advance_run_progress!(run, now: now, processed: 1, skipped: 1, row_number: item.row_number)
              next
            end

            match = ParticipantMatcher.match(
              event_id: locked_event.id,
              source_scope: staged_row.source_scope,
              member_id_digest: staged_row.member_id_digest,
              registration_number_digest: staged_row.registration_number_digest
            )

            case match.state
            when :conflict
              item.update!(status: "conflict", reason_code: "conflicting_aliases", processed_at: now)
              advance_run_progress!(run, now: now, processed: 1, skipped: 1, row_number: item.row_number)
            when :matched
              participant = match.participant
              if participant.issued?
                ParticipantMatcher.attach_aliases!(
                  participant: participant,
                  organization: locked_org,
                  event: locked_event,
                  source_scope: staged_row.source_scope,
                  member_id_digest: staged_row.member_id_digest,
                  registration_number_digest: staged_row.registration_number_digest,
                  member_id_value: staged_row.member_id_value,
                  registration_number_value: staged_row.registration_number_value
                )
                item.update!(
                  status: "already_issued",
                  reason_code: "already_issued",
                  roster_participant_id: participant.id,
                  order_id: participant.active_order_id,
                  ticket_id: participant.active_ticket_id,
                  processed_at: now
                )
                advance_run_progress!(run, now: now, processed: 1, already_issued: 1, row_number: item.row_number)
              else
                item.update!(
                  status: "skipped",
                  reason_code: "previously_voided",
                  roster_participant_id: participant.id,
                  processed_at: now
                )
                advance_run_progress!(run, now: now, processed: 1, skipped: 1, row_number: item.row_number)
              end
            when :none
              issued_result = issue_for_staged_row!(
                organization: locked_org,
                event: locked_event,
                actor: locked_actor,
                config: config,
                run: run,
                item: item,
                staged_row: staged_row,
                now: now
              )
              if issued_result == :stock_exhausted
                pause_run!(run, status: "paused_stock", reason: "insufficient_hold_capacity", at: now)
                stop = true
                stop_status = :paused_stock
                next
              end

              if issued_result.is_a?(Hash) && issued_result[:failed]
                item.update!(
                  status: "failed",
                  reason_code: issued_result[:reason_code],
                  processed_at: now
                )
                fail_run!(
                  run,
                  code: issued_result[:reason_code],
                  message: issued_result[:failure_message],
                  at: now
                )
                stop = true
                stop_status = :failed
                next
              end

              advance_run_progress!(
                run,
                now: now,
                processed: 1,
                issued: 1,
                held: issued_result[:no_email] ? 0 : 1,
                no_email: issued_result[:no_email] ? 1 : 0,
                row_number: item.row_number
              )
            end
          end
        rescue ActiveRecord::Deadlocked, ActiveRecord::SerializationFailure, Passes::Locking::LockSetChanged
          retries += 1
          raise
        ensure
          if lock_start
            lock_durations_ms << ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - lock_start) * 1000.0).round(3)
          end
        end
      end

      { retries: retries, stop: stop, stop_status: stop_status }
    end

    def issue_for_staged_row!(organization:, event:, actor:, config:, run:, item:, staged_row:, now:)
      no_email = staged_row.email_choice == "issue_without_email" || staged_row.email.blank?
      buyer_email = no_email ? Config.roster_placeholder_email : staged_row.email
      email_intent = no_email ? "no_email" : "held"

      ActiveRecord::Base.transaction(requires_new: true) do
        order = Commerce::OrderCreator.call(
          event: event,
          line_items: [{ ticket_type_id: config.ticket_type_id, quantity: 1 }],
          buyer_name: staged_row.display_name,
          buyer_email: buyer_email,
          sold_by: actor,
          payment_required: false,
          service_fee: false,
          complimentary: true,
          source: "roster_import",
          payment_method: "complimentary",
          enforce_buyer_limits: false,
          roster_issuance_context_locked: true,
          inventory_allocation_id: config.bulk_inventory_allocation_id
        ).order

        ticket = order.tickets.order(:id).first!

        participant = RosterParticipant.create!(
          organization: organization,
          event: event,
          active_order: order,
          active_ticket: ticket,
          display_name: staged_row.display_name,
          academy: staged_row.academy,
          division: staged_row.division,
          asjjf_member_id: staged_row.member_id_value,
          asjjf_gi_registration_number: staged_row.source_scope == "gi" ? staged_row.registration_number_value : nil,
          asjjf_no_gi_registration_number: staged_row.source_scope == "no_gi" ? staged_row.registration_number_value : nil,
          contact_email: no_email ? nil : staged_row.email,
          contact_hold_state: no_email ? (staged_row.contact_hold_state == "suppressed" ? "suppressed" : "absent") : "present",
          contact_hold_digest: no_email ? staged_row.contact_hold_digest : nil,
          email_delivery_intent: email_intent,
          issuance_status: "issued",
          source_channel: "bulk_import"
        )

        ParticipantMatcher.attach_aliases!(
          participant: participant,
          organization: organization,
          event: event,
          source_scope: staged_row.source_scope,
          member_id_digest: staged_row.member_id_digest,
          registration_number_digest: staged_row.registration_number_digest,
          member_id_value: staged_row.member_id_value,
          registration_number_value: staged_row.registration_number_value
        )

        RosterParticipantTicket.create!(
          organization: organization,
          event: event,
          roster_participant: participant,
          order: order,
          ticket: ticket,
          inventory_allocation_id: config.bulk_inventory_allocation_id,
          roster_commit_run: run,
          issuance_kind: "bulk_import",
          email_intent: email_intent,
          confirmation_state: email_intent,
          status: "active"
        )

        item.update!(
          status: "issued",
          roster_participant_id: participant.id,
          order_id: order.id,
          ticket_id: ticket.id,
          processed_at: now
        )

        { no_email: no_email, order: order, ticket: ticket, participant: participant }
      end
    rescue Commerce::OrderCreator::StockUnavailable
      :stock_exhausted
    rescue Commerce::OrderCreator::SalesClosed
      {
        failed: true,
        reason_code: "sales_closed",
        failure_message: "Event or ticket sales are closed for roster issuance."
      }
    rescue Commerce::OrderCreator::CheckoutError => e
      code = sanitize_checkout_failure_code(e)
      {
        failed: true,
        reason_code: code,
        failure_message: sanitized_checkout_failure_message(code)
      }
    rescue ActiveRecord::RecordInvalid
      {
        failed: true,
        reason_code: "ticket_creation_invalid",
        failure_message: "Ticket creation was refused due to invalid ticket state."
      }
    end

    def sanitize_checkout_failure_code(error)
      msg = error.message.to_s
      if msg.match?(/waiver/i)
        "conflicting_required_waiver"
      elsif msg.match?(/not currently on sale|not on sale|sales.*closed|cancelled|ended|paused/i)
        "sales_closed"
      elsif msg.match?(/ticket type.*not found|not available/i)
        "ticket_type_unavailable"
      else
        "checkout_refused"
      end
    end

    def sanitized_checkout_failure_message(code)
      case code
      when "conflicting_required_waiver"
        "An active required waiver applies to the reserved participant roster ticket type."
      when "sales_closed"
        "Event or ticket sales are closed for roster issuance."
      when "ticket_type_unavailable"
        "The reserved participant roster ticket type is unavailable."
      else
        "Ticket creation was refused by event checkout rules."
      end
    end

    def advance_run_progress!(run, now:, processed: 0, issued: 0, already_issued: 0, skipped: 0, held: 0, no_email: 0, row_number:)
      run.update!(
        processed_count: run.processed_count + processed,
        issued_count: run.issued_count + issued,
        already_issued_count: run.already_issued_count + already_issued,
        skipped_count: run.skipped_count + skipped,
        held_confirmation_count: run.held_confirmation_count + held,
        no_email_count: run.no_email_count + no_email,
        last_processed_row_number: [run.last_processed_row_number, row_number].max,
        lease_expires_at: now + lease_duration,
        last_heartbeat_at: now
      )
    end

    def pause_run!(run, status:, reason:, at:)
      run.recompute_progress_from_items!
      run.update!(
        status: status,
        paused_at: at,
        pause_reason: reason,
        lease_token: nil,
        lease_expires_at: nil,
        lease_epoch: run.lease_epoch + 1
      )
      AuditLogger.record!(
        action: "roster_issuance.commit_paused",
        auditable: run,
        actor: nil,
        organization: run.organization,
        event: run.event,
        metadata: {
          status: status,
          pause_reason: reason,
          issued_count: run.issued_count,
          processed_count: run.processed_count
        }
      )
    end

    def fail_run!(run, code:, message:, at:)
      run.recompute_progress_from_items!
      run.update!(
        status: "failed",
        failure_code: code,
        failure_message: message,
        lease_token: nil,
        lease_expires_at: nil,
        lease_epoch: run.lease_epoch + 1,
        completed_at: at
      )
      AuditLogger.record!(
        action: "roster_issuance.commit_failed",
        auditable: run,
        actor: nil,
        organization: run.organization,
        event: run.event,
        metadata: {
          failure_code: code,
          issued_count: run.issued_count,
          failed_count: run.failed_count,
          processed_count: run.processed_count
        }
      )
    end

    def expire_run!(run, code:, message:, at:)
      run.recompute_progress_from_items!
      run.update!(
        status: "expired",
        failure_code: code,
        failure_message: message,
        lease_token: nil,
        lease_expires_at: nil,
        lease_epoch: run.lease_epoch + 1,
        completed_at: at
      )
      AuditLogger.record!(
        action: "roster_issuance.commit_expired",
        auditable: run,
        actor: nil,
        organization: run.organization,
        event: run.event,
        metadata: {
          failure_code: code,
          issued_count: run.issued_count,
          processed_count: run.processed_count
        }
      )
    end

    def finalize_run!(lease_token:, lease_epoch:, lock_durations_ms:, lock_retries:)
      ActiveRecord::Base.transaction do
        run = RosterCommitRun.lock("FOR UPDATE").find(run_id)
        now = clock.call
        unless run.lease_valid?(token: lease_token, epoch: lease_epoch, at: now)
          raise StaleLeaseError, "Commit worker lease expired before finalization"
        end

        run.recompute_progress_from_items!
        still_pending = run.items.pending.exists?
        merged_metrics = merge_metrics(run.metrics, lock_durations_ms, lock_retries)

        if still_pending
          run.update!(
            metrics: merged_metrics,
            lease_expires_at: now + lease_duration,
            last_heartbeat_at: now
          )
          return :partial
        end

        run.update!(
          status: "completed",
          completed_at: now,
          lease_token: nil,
          lease_expires_at: nil,
          metrics: merged_metrics
        )

        AuditLogger.record!(
          action: "roster_issuance.commit_completed",
          auditable: run,
          actor: nil,
          organization: run.organization,
          event: run.event,
          metadata: {
            issued_count: run.issued_count,
            already_issued_count: run.already_issued_count,
            skipped_count: run.skipped_count,
            held_confirmation_count: run.held_confirmation_count,
            no_email_count: run.no_email_count,
            event_lock_max_ms: merged_metrics["event_lock_max_ms"],
            event_lock_p95_ms: merged_metrics["event_lock_p95_ms"],
            lock_retry_count: merged_metrics["lock_retry_count"]
          }.compact
        )

        :completed
      end
    end

    def merge_metrics(existing, durations, retries)
      prior = existing.is_a?(Hash) ? existing : {}
      count = prior["event_lock_count"].to_i + durations.size
      total = (prior["event_lock_total_ms"].to_f + durations.sum).round(3)
      max_ms = [prior["event_lock_max_ms"].to_f, durations.max.to_f].max.round(3)
      p95_ms = if durations.any?
        sorted = durations.sort
        idx = [(sorted.size * 0.95).ceil - 1, 0].max
        sorted[idx].round(3)
      else
        prior["event_lock_p95_ms"].to_f.round(3)
      end

      {
        "event_lock_count" => count,
        "event_lock_total_ms" => total,
        "event_lock_max_ms" => max_ms,
        "event_lock_p95_ms" => p95_ms,
        "lock_retry_count" => prior["lock_retry_count"].to_i + retries
      }
    end
  end
end

# frozen_string_literal: true

class PayoutCreator
  class PayoutError < StandardError; end

  def self.call(**)
    new(**).call
  end

  def initialize(settlement:, actor:, idempotency_key:, amount_cents: nil, request: nil, withholding_override_reason: nil)
    @settlement = settlement
    @actor = actor
    @idempotency_key = idempotency_key
    @requested_amount_cents = amount_cents&.to_i
    @request = request
    @withholding_override_reason = withholding_override_reason
  end

  def call
    existing = Payout.find_by(idempotency_key: idempotency_key)
    return validate_idempotent_replay!(existing) if existing

    payout, reserved = reserve!
    return payout unless reserved

    result = submit_payout!(payout)
    record_submission_outcome!(payout,
      provider_payout_id: result.provider_payout_id,
      status: result.status,
      initiated_at: Time.current,
      paid_at: result.status.to_s == "paid" ? Time.current : nil
    )
    payout
  rescue ActiveRecord::RecordInvalid => e
    raise PayoutError, e.record.errors.full_messages.to_sentence
  end

  private

  attr_reader :settlement, :actor, :idempotency_key, :requested_amount_cents, :request, :withholding_override_reason

  # Organization -> event -> payout (docs/LOCKING.md). The event row is the
  # lock every capture holds until it commits, so the hold check below and
  # the database's submission fence see any capture that committed first,
  # and a capture that starts later waits for this authorization. NO KEY
  # UPDATE on the organization, like the other payout paths that lock an
  # event: a capture holding the event may still insert its audit row
  # (organization FK KEY SHARE). The gateway call runs after these locks.
  #
  # Organizer fees are rechecked here too: a cash return or fee change that
  # committed after reserve! released its locks would otherwise go out with
  # this payout. Nothing was submitted, so the reservation is released
  # (failed) for finance to settle the fees and request a new payout.
  def submit_payout!(payout)
    fee_blocker = nil
    payout.organization.with_lock("FOR NO KEY UPDATE") do
      payout.event.lock!("FOR NO KEY UPDATE")
      payout.with_lock do
        raise PayoutError, "Payout was held before submission" unless payout.status_pending?
        raise PayoutError, Commerce::NeverFulfilledPayoutHold::MESSAGE if Commerce::NeverFulfilledPayoutHold.blocked?(payout.event)

        fee_blocker = OrganizerFees::Account.for(payout.event).payout_blocker(pending_payout: payout)
        if fee_blocker
          record_submission_error!(payout, status: :failed, failure_code: "organizer_fees_changed",
            failure_message: fee_blocker)
          next
        end

        PayoutWithholdingGuard.call(payout: payout, actor: actor, request: request)
        AuditLogger.record!(action: "payout.submission_requested", auditable: payout, actor: actor,
          organization: payout.organization, event: payout.event, outcome: "requested",
          deduplication_key: "payout:#{payout.id}:submission_requested",
          metadata: { amount_cents: payout.amount_cents, currency: payout.currency,
            settlement_id: settlement.id }, request: request)
      end
    end
    raise PayoutError, fee_blocker if fee_blocker

    perform_provider_submission!(payout)
  rescue PayoutWithholdingGuard::WithholdingError => e
    raise PayoutError, e.message
  end

  def perform_provider_submission!(payout)
    PayoutGateway.submit(payout)
  rescue PayoutGateway::PayoutError => e
    record_submission_error!(
      payout,
      status: :failed,
      failure_code: "provider_unavailable",
      failure_message: e.message
    )
    raise PayoutError, e.message
  rescue PayoutError
    raise
  rescue StandardError => e
    # A timeout or unexpected adapter exception can leave the provider result
    # ambiguous. Keep the amount committed until finance reconciles it so a
    # retry cannot create a duplicate payout.
    record_submission_error!(
      payout,
      status: :processing,
      failure_code: "provider_result_unknown",
      failure_message: e.message
    )
    Sentry.capture_exception(e)
    raise PayoutError, "Payout provider result is unknown; reconcile this payout before retrying"
  end

  def record_submission_error!(payout, status:, failure_code:, failure_message:)
    record_submission_outcome!(payout, status: status, initiated_at: Time.current,
      failure_code: failure_code, failure_message: failure_message)
  end

  def record_submission_outcome!(payout, **attributes)
    AuditContext.set(fail_open: true) { record_observed_submission!(payout, **attributes) }
  end

  def record_observed_submission!(payout, **attributes)
    Payout.transaction do
      # The same organization -> event -> payout order as the submission.
      payout.organization.lock!("FOR NO KEY UPDATE")
      payout.event.lock!("FOR NO KEY UPDATE")
      payout.lock!
      provider_result = attributes.dup
      withholding_review = false
      if %w[paid processing].include?(attributes[:status].to_s)
        begin
          PayoutWithholdingGuard.call(payout: payout, actor: actor, request: request,
            allow_recalculation: false)
        rescue PayoutWithholdingGuard::WithholdingError
          withholding_review = true
          attributes = attributes.merge(status: :processing, failure_code: "withholding_review_required",
            failure_message: "Provider outcome needs withholding review before payment can be recorded")
        end
      end
      before_data = payout.attributes.slice("status", "provider_payout_id", "paid_at")
      terminal = payout.status_paid? || payout.status_failed? || payout.status_reversed?
      incoming_paid = attributes[:status].to_s == "paid"
      same_transfer = payout.provider_payout_id == attributes[:provider_payout_id]
      conflict = terminal && incoming_paid && (payout.status_failed? || !same_transfer)
      action = withholding_review ? "payout.withholding_review_required" : "payout.#{attributes.fetch(:status)}"
      if payout.status_held?
        if incoming_paid
          payout.update!(provider_payout_id: attributes[:provider_payout_id] || payout.provider_payout_id,
            initiated_at: attributes[:initiated_at] || payout.initiated_at,
            failure_code: "provider_result_conflict",
            failure_message: "Provider reported payment after cancellation hold; reconcile before recording")
          action = "payout.provider_result_conflict"
        elsif attributes[:provider_payout_id].present? || attributes[:status].to_s == "processing"
          payout.update!(provider_payout_id: attributes[:provider_payout_id] || payout.provider_payout_id,
            initiated_at: attributes[:initiated_at] || payout.initiated_at,
            failure_code: "provider_result_conflict",
            failure_message: "Provider reported an in-flight transfer after cancellation hold; reconcile before releasing")
          action = "payout.provider_result_conflict"
        else
          action = "payout.late_result_held"
        end
      elsif conflict
        # Conflicting transfer evidence cannot silently release funds or erase
        # the operator's evidence. Reopen review, retaining the old identity in
        # the row and both outcomes in the immutable audit trail.
        payout.update!(status: :processing, failure_code: "provider_result_conflict",
          failure_message: "Late provider payment conflicts with a recorded outcome; reconcile before retrying")
        action = "payout.provider_result_conflict"
      elsif terminal
        action = "payout.late_result_ignored"
      else
        shortfall = incoming_paid && payout.status_processing? ? PayeeWithholdingBalance.shortfall_for(payout) : 0
        attributes = attributes.merge(under_withheld_cents: shortfall) if shortfall.positive?
        payout.update!(attributes)
        if shortfall.positive?
          AuditLogger.record!(action: "payout.under_withholding_carried", auditable: payout, actor: actor,
            organization: payout.organization, before_data: { under_withheld_cents: 0 },
            after_data: { under_withheld_cents: shortfall }, request: request)
        end
        if incoming_paid && payout.carried_withholding_cents.positive?
          AuditLogger.record!(action: "payout.under_withholding_collected", auditable: payout, actor: actor,
            organization: payout.organization, metadata: { amount_cents: payout.carried_withholding_cents }, request: request)
        end
      end
      AuditLogger.record!(action: action, auditable: payout, actor: actor,
        organization: payout.organization, event: payout.event, before_data: before_data,
        after_data: payout.attributes.slice("status", "provider_payout_id", "paid_at"),
        metadata: { amount_cents: payout.amount_cents, settlement_id: settlement.id,
          failure_code: attributes[:failure_code],
          provider_result: provider_result.slice(:status, :provider_payout_id, :failure_code) },
        source: "provider", outcome: submission_audit_outcome(action, attributes),
        deduplication_key: "payout:#{payout.id}:#{action}:#{Digest::SHA256.hexdigest(JSON.generate(provider_result.slice(:status, :provider_payout_id, :failure_code).stringify_keys.sort.to_h))}",
        request: request)
    end
  end

  def reserve!
    Payout.transaction do
      # FOR NO KEY UPDATE, like the finalizer and reserves (docs/LOCKING.md):
      # serializes payout reservations and every organization money writer
      # without blocking an order lifecycle's audit FK on the organization.
      settlement.organization.lock!("FOR NO KEY UPDATE")
      settlement.event.lock!("FOR NO KEY UPDATE")
      settlement.lock!
      existing = Payout.find_by(idempotency_key: idempotency_key)
      return [validate_idempotent_replay!(existing), false] if existing

      raise PayoutError, "Settlement must be finalized" unless settlement.status_finalized?
      if EventCancellationRefunds.unresolved?(settlement.event)
        raise PayoutError, "Finish cancellation refunds before paying out this event"
      end
      if RefundReconciliationQueue.outstanding_for_event?(settlement.event)
        raise PayoutError, "Resolve outstanding refund liabilities before paying out this event"
      end
      raise PayoutError, Commerce::NeverFulfilledPayoutHold::MESSAGE if Commerce::NeverFulfilledPayoutHold.blocked?(settlement.event)
      if (fee_blocker = OrganizerFees::Account.for(settlement.event).payout_blocker)
        raise PayoutError, fee_blocker
      end
      current_digest = Settlements::Calculator.call(settlement.event).attributes[:source_digest]
      if current_digest != settlement.source_digest
        raise PayoutError, "Financial activity changed; finalize a new settlement before paying out"
      end

      tax = settlement.organization.organizer_tax_information
      withholding_review = tax.nil? || tax.certified_at.nil? || tax.backup_withholding_required?
      account = settlement.organization.payout_account
      if account.nil? && withholding_review
        candidate = settlement.organization.connected_accounts.find_by(id: settlement.organization.payout_connected_account_id)
        if candidate&.payout_supported? && candidate.externally_ready? && candidate.active_payment_readiness_approval.present?
          account = candidate
        end
      end
      raise PayoutError, "A payout-ready connected account is required" unless account

      available = [
        settlement.available_to_payout_cents,
        OrganizationPayoutBalance.available_cents(settlement.organization)
      ].min
      amount = requested_amount_cents || available
      raise PayoutError, "Payout amount must be positive" unless amount.positive?
      raise PayoutError, "Payout amount exceeds the available balance" if amount > available

      withholding = BackupWithholding.for_payout(organization: settlement.organization,
        amount_cents: amount, actor: actor, override_reason: withholding_override_reason)

      # This release's reader leaves never-fulfilled orders out; the database
      # lets only such a reader create a payout on an event that has one.
      payout = FinancialIntegrity.with_settlement_reader do
        settlement.payouts.create!(
          organization: settlement.organization,
          event: settlement.event,
          connected_account: account,
          provider: account.provider,
          idempotency_key: idempotency_key,
          amount_cents: amount,
          currency: settlement.currency,
          status: :pending,
          payee_snapshot: account.safe_payout_details,
          payee_approval_digest: account.provider == "manual" ? account.bank_destination_digest :
            (account.provider == "check" ? account.readiness_state_digest : nil),
          tax_information_snapshot: Payout.tax_snapshot(tax), tax_information_tin: tax&.tin,
          tax_approval_digest: account.readiness_state_digest,
          **withholding
        )
      end
      PayoutLineAllocator.record!(payout)
      AuditLogger.record!(action: "payout.created", auditable: payout, actor: actor,
        organization: payout.organization, event: payout.event, outcome: "requested",
        deduplication_key: "payout:#{payout.id}:created",
        after_data: { status: payout.status, amount_cents: payout.amount_cents, currency: payout.currency },
        metadata: { settlement_id: settlement.id }, request: request)
      if withholding[:withholding_override_reason].present?
        AuditLogger.record!(action: "payout.backup_withholding_overridden", auditable: payout, actor: actor,
          organization: payout.organization, metadata: { reason: withholding[:withholding_override_reason] }, request: request)
      end
      [payout, true]
    end
  rescue ActiveRecord::RecordNotUnique
    [validate_idempotent_replay!(Payout.find_by!(idempotency_key: idempotency_key)), false]
  rescue BackupWithholding::WithholdingError => e
    raise PayoutError, e.message
  end

  def validate_idempotent_replay!(payout)
    requested_amount_matches = requested_amount_cents.nil? || requested_amount_cents == payout.amount_cents
    unless payout.settlement_id == settlement.id && requested_amount_matches
      raise PayoutError, "Idempotency-Key was already used for a different payout request"
    end

    payout
  end

  def submission_audit_outcome(action, attributes)
    return "unknown" if %w[payout.provider_result_conflict payout.withholding_review_required].include?(action) ||
      attributes[:failure_code] == "provider_result_unknown"
    return "failed" if attributes[:status].to_s == "failed"
    return "succeeded" if attributes[:status].to_s == "paid"

    "requested"
  end
end

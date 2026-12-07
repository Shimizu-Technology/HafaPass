# frozen_string_literal: true

module OrganizerFees
  # Moves an event's organizer fee account. Every write runs under
  # organization FOR NO KEY UPDATE → event FOR NO KEY UPDATE → agreement
  # (docs/LOCKING.md, "Organizer fees"), the same prefix as the reserve,
  # finalizer and payout paths, and rechecks its state after the locks.
  #
  # settle!   assesses the active agreement (posting only the change since the
  #           last assessment, so a retry posts nothing), returns any
  #           overcharge, then deducts what is due and not invoiced, up to this
  #           event's card proceeds after the reserve and every paid or
  #           in-flight transfer. The deduction is an ordinary balance
  #           adjustment on this event, so statements, the finalizer and
  #           PayoutCreator see it like any other adjustment.
  # invoice!  hands what is due and could not be deducted to an invoice.
  # void_invoice!, record_collection!, correct! record finance's own actions,
  #           each audited and idempotent by key.
  #
  # Nothing here moves money. Settled amounts change the event's statement,
  # so finance finalizes a new statement version afterwards; finalized
  # versions are never touched.
  class Settler
    class SettlementError < StandardError; end
    # The same idempotency key or invoice number arrived with a different
    # request. Nothing is posted; the API answers 409.
    class ConflictError < SettlementError; end

    MIN_REASON_LENGTH = 10
    CORRECTION_KINDS = %w[credit charge collection_refund].freeze

    def self.settle!(**)
      new(**).settle!
    end

    def self.invoice!(**)
      new(**).invoice!
    end

    def self.void_invoice!(**)
      new(**).void_invoice!
    end

    def self.record_collection!(**)
      new(**).record_collection!
    end

    def self.correct!(**)
      new(**).correct!
    end

    def self.reconcile_return!(**)
      new(**).reconcile_return!
    end

    def initialize(event:, actor:, request: nil, **options)
      @event = event
      @actor = actor
      @request = request
      @options = options
    end

    def settle!
      authorize!
      with_locks do |agreement|
        account = Account.new(event, agreement: agreement)
        raise SettlementError, "Organizer fees are not active for this event" unless account.chargeable?
        unless event.completed? || event.cancelled?
          raise SettlementError, "Complete the event before settling organizer fees"
        end
        if (blocker = Settlements::Finalizer.open_money_blocker(event))
          raise SettlementError, "#{blocker} before settling organizer fees"
        end
        raise SettlementError, account.blockers.join(". ") if account.blockers.any?

        schedule = PayoutSchedule.for(event)
        if (guard = payout_guard(schedule))
          raise SettlementError, guard
        end

        posted = []
        account.assessment_deltas.each do |line, delta|
          next if delta.zero?

          posted << assess!(agreement, account, line, delta)
        end
        account = Account.new(event, agreement: agreement)
        posted.concat(rebalance!(agreement, account))

        account = Account.new(event, agreement: agreement)
        schedule = PayoutSchedule.for(event)
        available = [schedule.owed_cents, 0].max
        amount = [account.uninvoiced_due_cents, available].min
        posted << deduct!(agreement, account, amount, available) if amount.positive?

        result = Account.new(event, agreement: agreement)
        audit!("organizer_fees.settled", agreement, metadata: {
          entry_ids: posted.map(&:id), units: result.count.units, deducted_cents: amount.positive? ? amount : 0,
          available_cents: available, due_cents: result.due_cents, invoice_open_cents: result.invoice_open_cents,
          uninvoiced_due_cents: result.uninvoiced_due_cents
        })
        result
      end
    end

    def invoice!
      authorize!
      reference = text_option(:invoice_reference, "Invoice number", min: 3)
      with_locks do |agreement|
        account = Account.new(event, agreement: agreement)
        raise SettlementError, "Organizer fees are not active for this event" unless account.chargeable?

        replay = account.entries.find { |entry| entry.kind == "invoice" && entry.invoice_reference == reference }
        if replay
          if amount_requested? && amount_option(default: nil) != replay.amount_cents
            raise ConflictError, "Invoice #{reference} was already recorded for #{money(replay.amount_cents)}"
          end
          next account
        end

        # Like settlement: while the event still sells, card proceeds that
        # arrive before it closes would cover the fee.
        unless event.completed? || event.cancelled?
          raise SettlementError, "Complete the event before invoicing organizer fees"
        end
        unless account.assessment_current? && account.blockers.empty?
          raise SettlementError, "Settle organizer fees before invoicing the remainder"
        end
        # Card proceeds come first: while this event has any, an undecided
        # reserve or another payout hold blocks the invoice too, so settlement
        # can deduct what they cover once it is resolved.
        schedule = PayoutSchedule.for(event)
        if account.uninvoiced_due_cents.positive? && schedule.owed_cents.positive?
          raise SettlementError, payout_guard(schedule) ||
            "This event still has card proceeds to deduct from; settle organizer fees first"
        end
        amount = amount_option(default: account.uninvoiced_due_cents)
        raise SettlementError, "There is nothing left to invoice" unless account.uninvoiced_due_cents.positive?
        if amount > account.uninvoiced_due_cents
          raise SettlementError, "The invoice cannot be more than the #{money(account.uninvoiced_due_cents)} still due"
        end

        issued_on = PayoutCalendar.today(event)
        entry = post_entry!(agreement, kind: "invoice", source: "manual", amount_cents: amount, invoice_delta_cents: amount,
          invoice_reference: reference, invoice_due_on: issued_on + agreement.invoice_due_days,
          reason: "Invoice #{reference}: organizer fees not covered by card proceeds, due in #{agreement.invoice_due_days} days",
          key: "invoice:#{agreement.id}:#{reference}")
        audit!("organizer_fees.invoiced", agreement, entry: entry)
        Account.new(event, agreement: agreement)
      end
    end

    # Withdraws part of what is open on invoices: on the named invoice, or
    # the oldest open invoices first.
    def void_invoice!
      authorize!
      reason = text_option(:reason, "Reason", min: MIN_REASON_LENGTH)
      key = key_option
      reference = invoice_reference_option
      with_locks do |agreement|
        account = Account.new(event, agreement: agreement)
        next account if replayed?(account, key, kind: "invoice_void", invoice_reference: reference, reason: reason)

        open = open_on(account, reference)
        amount = amount_option(default: open)
        raise SettlementError, "No invoice is open for this event" unless open.positive?
        if amount > open
          raise SettlementError, "Only #{money(open)} is open on #{reference ? "invoice #{reference}" : "invoices"}"
        end

        entry = post_entry!(agreement, kind: "invoice_void", source: "manual", amount_cents: amount,
          invoice_delta_cents: -amount, invoice_reference: reference, reason: reason, key: key,
          metadata: amount_binding)
        audit!("organizer_fees.invoice_voided", agreement, entry: entry)
        Account.new(event, agreement: agreement)
      end
    end

    # Money the organizer paid outside HåfaPass: an invoice payment, or fees
    # settled by hand before activation (so a later activation cannot charge
    # them again). It may cite the manual debit that already took it from this
    # event's proceeds; each adjustment can be cited once, and a cited debit
    # can no longer be reversed (OrganizerFeeIntegrity). A payment that names
    # an invoice applies to that invoice and cannot be more than its open
    # balance; one that names none applies to the oldest open invoices.
    def record_collection!
      authorize!
      reference = text_option(:reference, "Payment reference", min: 3)
      note = text_option(:note, "Note", min: 0)
      received_on = received_on_option
      key = key_option
      invoice_reference = invoice_reference_option
      adjustment_id = options[:balance_adjustment_id].to_s.strip.presence
      with_locks do |agreement|
        raise SettlementError, "Save an organizer fee agreement for this event first" unless agreement

        account = Account.new(event, agreement: agreement)
        if replayed?(account, key, kind: "collection", reference: reference, reason: note,
          invoice_reference: invoice_reference, balance_adjustment_id: adjustment_id&.to_i,
          metadata: { received_on: received_on })
          next account
        end

        amount = amount_option(default: nil)
        adjustment = cited_adjustment(adjustment_id, amount)
        open = open_on(account, invoice_reference)
        if invoice_reference && amount > open
          raise SettlementError, "Only #{money(open)} is open on invoice #{invoice_reference}; " \
            "record the rest as a separate payment"
        end

        applied = [amount, open].min
        entry = post_entry!(agreement, kind: "collection", source: "manual", amount_cents: amount,
          invoice_delta_cents: -applied, reference: reference, invoice_reference: invoice_reference,
          balance_adjustment: adjustment, reason: note, key: key,
          metadata: { applied_to_invoice_cents: applied, received_on: received_on }.compact.merge(amount_binding))
        rebalanced = rebalance!(agreement, Account.new(event, agreement: agreement))
        audit!("organizer_fees.collection_recorded", agreement, entry: entry,
          metadata: { rebalance_entry_ids: rebalanced.map(&:id) })
        Account.new(event, agreement: agreement)
      end
    end

    # An audited correction: a credit or extra charge on one fee line, or
    # handing back an overpaid collection (never more than the overpayment, so
    # a hand-back cannot make a paid fee due again). Credits are rebalanced at
    # once, so an overcharge already deducted goes back to this event's
    # proceeds.
    def correct!
      authorize!
      kind = options[:kind].to_s
      raise SettlementError, "Choose a credit, a charge or a collection refund" unless CORRECTION_KINDS.include?(kind)

      reason = text_option(:reason, "Reason", min: MIN_REASON_LENGTH)
      key = key_option
      line = kind == "collection_refund" ? nil : options[:line].to_s
      if line && !OrganizerFeeAgreement::LINES.include?(line)
        raise SettlementError, "Choose the cash ticket fee or the event support package"
      end

      with_locks do |agreement|
        account = Account.new(event, agreement: agreement)
        raise SettlementError, "Organizer fees are not active for this event" unless account.chargeable?
        next account if replayed?(account, key, kind: kind, line: line, reason: reason)

        amount = amount_option(default: nil)
        if kind == "credit" && amount > account.line_charged_cents(line)
          raise SettlementError, "A credit cannot be more than the #{money(account.line_charged_cents(line))} charged on this line"
        end
        if kind == "collection_refund"
          overpaid = [[-account.due_cents, account.collected_cents].min, 0].max
          if amount > overpaid
            raise SettlementError, "Only #{money(overpaid)} was overpaid outside HåfaPass and can be handed back"
          end
        end

        delta = kind == "credit" ? -amount : amount
        entry = post_entry!(agreement, kind: kind, line: line, source: "manual", amount_cents: amount,
          due_delta_cents: delta, reason: reason, key: key, metadata: amount_binding)
        rebalanced = rebalance!(agreement, Account.new(event, agreement: agreement))
        audit!("organizer_fees.corrected", agreement, entry: entry, metadata: { rebalance_entry_ids: rebalanced.map(&:id) })
        Account.new(event, agreement: agreement)
      end
    end

    # Finance's audited answer for a cash return recorded by amount only: how
    # many paid ticket units it returned (0 when it returned none, for example
    # a price correction). It clears that return's blocker; the next
    # settlement counts it. A wrong count is corrected by a new decision that
    # names the one it replaces (replaces_reconciliation_id); the original
    # stays on record, and the next settlement assesses the difference.
    # Together the decisions on an order never exclude more paid tickets than
    # it has left after its ticket-selected returns.
    def reconcile_return!
      authorize!
      reason = text_option(:reason, "Reason", min: MIN_REASON_LENGTH)
      units = options[:excluded_units].to_s.strip
      raise SettlementError, "Enter how many tickets this return covered (0 or more)" unless units.match?(/\A\d+\z/)

      replaces_id = options[:replaces_reconciliation_id].to_s.strip.presence
      with_locks do |agreement|
        account = Account.new(event, agreement: agreement)
        raise SettlementError, "Organizer fees are not active for this event" unless account.chargeable?

        replaced = replaced_reconciliation(agreement, replaces_id)
        pending = if replaced
          account.count.reconciled_returns.find { |item| item[:refund_id] == replaced.refund_id }
        else
          account.count.amount_only_returns.find { |item| item[:refund_id].to_s == options[:refund_id].to_s }
        end
        unless pending
          raise SettlementError, replaced ? "That decision is not on an amount-only cash return of this event" :
            "That return is not an unreconciled amount-only cash return on this event"
        end
        if replaced && options[:refund_id].present? && options[:refund_id].to_s != replaced.refund_id.to_s
          raise SettlementError, "That decision belongs to another return"
        end

        # Uncapped: the count caps an order's exclusions at what it sold, so
        # the capped figure would hide units this decision cannot claim.
        order = account.count.orders.find { |item| item.order_id == pending[:order_id] }
        left = [order.sold_units - order.selected_units - order.reconciled_units + replaced&.excluded_units.to_i, 0].max
        if units.to_i > left
          raise SettlementError, "The order has #{left} paid #{"ticket".pluralize(left)} not already returned"
        end

        reconciliation = agreement.organizer_fee_unit_reconciliations.create!(refund_id: pending[:refund_id],
          excluded_units: units.to_i, reason: reason, created_by_user: actor, supersedes: replaced)
        AuditLogger.record!(action: "organizer_fees.return_reconciled", auditable: agreement, actor: actor,
          organization: event.organization, event: event,
          before_data: replaced ? { "excluded_units" => replaced.excluded_units } : {},
          after_data: { "excluded_units" => reconciliation.excluded_units },
          metadata: { agreement_id: agreement.id, refund_id: pending[:refund_id], order_id: pending[:order_id],
            amount_cents: pending[:amount_cents], reason: reason, reconciliation_id: reconciliation.id,
            replaces_reconciliation_id: replaced&.id }.compact, request: request)
        Account.new(event, agreement: agreement)
      end
    rescue ActiveRecord::RecordNotUnique
      raise ConflictError, "That return was already reconciled; reload and correct the latest decision instead"
    end

    private

    attr_reader :event, :actor, :request, :options

    def authorize!
      raise SettlementError, "Administrator access is required" unless actor&.persisted? && actor.admin?
    end

    def with_locks
      OrganizerFeeEntry.transaction do
        event.organization.lock!("FOR NO KEY UPDATE")
        event.lock!("FOR NO KEY UPDATE")
        agreement = OrganizerFeeAgreement.lock.find_by(event_id: event.id)
        if agreement && agreement.organization_id != event.organization_id
          raise SettlementError, "This agreement belongs to another organization"
        end

        yield agreement
      end
    end

    # The same holds PayoutCreator applies, plus the reserve order: the 10%
    # reserve is worked out on card proceeds before organizer fees, so a fee is
    # deducted only after the reserve is held or deliberately skipped.
    def payout_guard(schedule)
      if event.organization.payouts.exists?(failure_code: "provider_result_conflict")
        return "Reconcile the conflicting payout result before settling organizer fees"
      end
      if RefundReconciliationQueue.outstanding_for_event?(event)
        return "Resolve outstanding refund liabilities before settling organizer fees"
      end
      return Commerce::NeverFulfilledPayoutHold::MESSAGE if Commerce::NeverFulfilledPayoutHold.blocked?(event)

      reserve_decided = schedule.reserve_hold_posted? || schedule.reserve_skipped? || schedule.payout_committed? ||
        schedule.suggested_reserve_cents.zero?
      return if reserve_decided

      "Hold the chargeback reserve (or finalize without one) before settling organizer fees"
    end

    def assess!(agreement, account, line, delta)
      units, rate, dates = if line == "cash_ticket_fee"
        [account.count.units, agreement.cash_ticket_fee_cents, nil]
      else
        [agreement.assisted_dates.size, agreement.assisted_day_rate_cents, agreement.assisted_dates]
      end
      label = line == "cash_ticket_fee" ? "#{units} paid cash #{"ticket".pluralize(units)} × #{money(rate)}" :
        "#{units} assisted event #{"day".pluralize(units)} × #{money(rate)}"
      post_entry!(agreement, kind: delta.positive? ? "charge" : "credit", line: line, source: "assessment",
        amount_cents: delta.abs, due_delta_cents: delta, units: units, rate_cents: rate, assisted_days: dates,
        reason: "#{Account::LINE_LABELS.fetch(line)}: #{label} (#{delta.positive? ? "charged" : "credited"} " \
          "#{money(delta.abs)})",
        metadata: { target_cents: account.targets.fetch(line), previously_assessed_cents: account.assessed.fetch(line),
          terms_revision: agreement.terms_revision })
    end

    # Keeps the account consistent after a credit: an invoice never claims
    # more than is due, and an overcharge already deducted from this event's
    # proceeds goes back to them. What was collected by hand beyond that stays
    # visible as a negative balance for finance to return.
    def rebalance!(agreement, account)
      posted = []
      excess_invoice = account.invoice_open_cents - [account.due_cents, 0].max
      if excess_invoice.positive?
        posted << post_entry!(agreement, kind: "invoice_void", source: "settlement", amount_cents: excess_invoice,
          invoice_delta_cents: -excess_invoice, reason: "Invoice reduced: the amount due fell after a credit")
        account = Account.new(event, agreement: agreement)
      end
      overcharge = [-account.due_cents, account.deducted_cents].min
      if overcharge.positive?
        adjustment = post_adjustment!(kind: "organizer_fee_credit", amount_cents: overcharge,
          reason: "HåfaPass organizer fees returned: #{money(overcharge)} credited after a correction")
        posted << post_entry!(agreement, kind: "deduction_reversal", source: "settlement", amount_cents: overcharge,
          due_delta_cents: overcharge, balance_adjustment: adjustment,
          reason: "Organizer fees credited back to this event's card proceeds")
      end
      posted
    end

    def deduct!(agreement, account, amount, available)
      parts = account.lines.map do |line|
        line[:key] == "cash_ticket_fee" ? "#{line[:units]} cash #{"ticket".pluralize(line[:units])} × #{money(line[:rate_cents])}" :
          "#{line[:units]} assisted #{"day".pluralize(line[:units])} × #{money(line[:rate_cents])}"
      end
      adjustment = post_adjustment!(kind: "organizer_fee_deduction", amount_cents: -amount,
        reason: "HåfaPass organizer fees deducted from card proceeds (#{parts.join(" + ")})")
      post_entry!(agreement, kind: "deduction", source: "settlement", amount_cents: amount, due_delta_cents: -amount,
        balance_adjustment: adjustment,
        reason: "Deducted from this event's card proceeds after the reserve and transfers",
        metadata: { available_cents: available, due_before_cents: account.due_cents,
          invoice_open_cents: account.invoice_open_cents })
    end

    def post_adjustment!(kind:, amount_cents:, reason:)
      organization = event.organization
      adjustment = organization.balance_adjustments.create!(event: event, created_by_user: actor, kind: kind,
        amount_cents: amount_cents, currency: organization.currency, status: :posted, reason: reason,
        effective_at: Time.current)
      AuditLogger.record!(action: "balance_adjustment.posted", auditable: adjustment, actor: actor,
        organization: organization, event: event,
        after_data: adjustment.attributes.slice("id", "event_id", "kind", "amount_cents", "currency", "status", "reason"),
        metadata: { source: "organizer_fees" }, request: request)
      adjustment
    end

    # The unique indexes are the last word under the locks: a key another
    # event's request took at the same moment, or a citation that raced, is a
    # conflict for the caller to reload, not a server error.
    def post_entry!(agreement, kind:, source:, amount_cents:, reason:, due_delta_cents: nil, invoice_delta_cents: 0,
      key: nil, **attributes)
      due_delta_cents ||= case kind
      when "deduction", "collection", "credit" then -amount_cents
      when "deduction_reversal", "collection_refund", "charge" then amount_cents
      else 0
      end
      sequence = agreement.organizer_fee_entries.maximum(:sequence).to_i + 1
      agreement.organizer_fee_entries.create!(organization: event.organization, event: event, sequence: sequence,
        kind: kind, source: source, amount_cents: amount_cents, due_delta_cents: due_delta_cents,
        invoice_delta_cents: invoice_delta_cents, reason: reason, created_by_user: actor,
        idempotency_key: key || "organizer_fee:#{agreement.id}:#{sequence}", **attributes)
    rescue ActiveRecord::RecordInvalid => e
      raise SettlementError, e.record.errors.full_messages.to_sentence
    rescue ActiveRecord::RecordNotUnique => e
      raise ConflictError, e.message.include?("idempotency_key") ? "Idempotency key was already used for another request" :
        "Another organizer fee change was recorded at the same time; reload and try again"
    end

    # A retry with the same key returns the account unchanged. The key binds
    # the whole request: the same key with a different action, line, cited
    # adjustment, invoice, reference, reason, receipt date or amount is
    # refused, never answered with the earlier result. Whether an amount was
    # supplied is part of the request: a void that omitted it (and so took what
    # was open) replays only without one, and a request that named an amount
    # never replays as "whatever is open". Amounts compare as parsed cents, so
    # "0050" replays "50".
    def replayed?(account, key, kind:, metadata: {}, **expected)
      entry = account.entries.find { |candidate| candidate.idempotency_key == key }
      return false unless entry

      if entry.kind == kind && (entry.metadata.to_h["amount_supplied"] != amount_requested? ||
          (amount_requested? && amount_option(default: nil) != entry.amount_cents))
        raise ConflictError, "Idempotency key was already used for a different amount"
      end
      if entry.kind != kind || expected.any? { |attribute, value| entry.public_send(attribute) != value } ||
          metadata.any? { |field, value| entry.metadata.to_h[field.to_s] != value }
        raise ConflictError, "Idempotency key was already used for a different request"
      end

      true
    end

    def amount_requested?
      options[:amount_cents].to_s.strip.present?
    end

    # Stored on the entry so a retry can be matched to how the amount was given.
    def amount_binding
      { amount_supplied: amount_requested? }
    end

    def key_option
      key = options[:idempotency_key].to_s.strip
      raise SettlementError, "An idempotency key is required" unless key.match?(/\A[A-Za-z0-9:_-]{8,120}\z/)
      if OrganizerFeeEntry.where(idempotency_key: "manual:#{key}").where.not(event_id: event.id).exists?
        raise ConflictError, "Idempotency key was already used for a different event"
      end

      "manual:#{key}"
    end

    def invoice_reference_option
      reference = options[:invoice_reference].to_s.strip
      return nil if reference.empty?

      text_option(:invoice_reference, "Invoice number", min: 3)
    end

    # What is open on the named invoice, or on all invoices.
    def open_on(account, reference)
      return [account.invoice_open_cents, 0].max unless reference

      invoice = account.open_invoices.find { |candidate| candidate[:reference] == reference }
      raise SettlementError, "Invoice #{reference} is not open on this event" unless invoice

      invoice[:open_cents]
    end

    def received_on_option
      text = options[:received_on].to_s.strip
      return nil if text.empty?
      raise SettlementError, BackupWithholding::TIN_WARNING unless BackupWithholding.safe_text?(text)

      date = Date.iso8601(text) if text.match?(/\A\d{4}-\d{2}-\d{2}\z/)
      raise SettlementError, "Received on must be a date like 2027-02-10" unless date
      raise SettlementError, "Received on cannot be in the future" if date > PayoutCalendar.today(event)

      date.iso8601
    rescue Date::Error
      raise SettlementError, "Received on must be a date like 2027-02-10"
    end

    def replaced_reconciliation(agreement, id)
      return nil unless id

      replaced = agreement.organizer_fee_unit_reconciliations.find_by(id: id)
      raise SettlementError, "That return decision is not on this agreement" unless replaced
      if agreement.organizer_fee_unit_reconciliations.exists?(supersedes_id: replaced.id)
        raise ConflictError, "That decision was already corrected; reload and correct the latest one"
      end

      replaced
    end

    def amount_option(default:)
      value = options[:amount_cents]
      return default if (value.nil? || value.to_s.strip.empty?) && default
      raise SettlementError, "Amount must be whole cents" unless value.to_s.strip.match?(/\A\d+\z/)

      amount = value.to_i
      raise SettlementError, "Amount must be positive" unless amount.positive?

      amount
    end

    def text_option(key, label, min:)
      text = options[key].to_s.strip
      raise SettlementError, "#{label} must be at least #{min} characters" if text.length < min
      raise SettlementError, "#{label} is too long" if text.length > 1_000
      raise SettlementError, BackupWithholding::TIN_WARNING unless BackupWithholding.safe_text?(text)

      text.presence
    end

    # The debit must already be in the event's ledger (the calculator counts
    # an adjustment only from its effective time), so the collection never
    # reduces the fee before the debit reduces the proceeds.
    def cited_adjustment(id, amount)
      return nil unless id

      adjustment = event.balance_adjustments.lock.find_by(id: id)
      raise SettlementError, "That adjustment is not on this event" unless adjustment
      unless adjustment.kind == "manual_debit" && adjustment.status_posted? && adjustment.reversal_of_id.nil?
        raise SettlementError, "Only a posted manual debit on this event can be cited as a fee collection"
      end
      if adjustment.effective_at > Time.current
        raise SettlementError, "That manual debit is not effective yet; cite it once it takes effect"
      end
      if OrganizerFeeEntry.exists?(balance_adjustment_id: adjustment.id)
        raise SettlementError, "That adjustment is already cited by an organizer fee entry"
      end
      if amount > -adjustment.amount_cents
        raise SettlementError, "The collection cannot be more than the #{money(-adjustment.amount_cents)} debited"
      end

      adjustment
    end

    def audit!(action, agreement, entry: nil, metadata: {})
      AuditLogger.record!(action: action, auditable: entry || agreement, actor: actor,
        organization: event.organization, event: event,
        after_data: entry ? entry.attributes.slice("id", "kind", "line", "amount_cents", "due_delta_cents",
          "invoice_delta_cents", "invoice_reference", "invoice_due_on") : {},
        metadata: metadata.merge(agreement_id: agreement.id), request: request)
    end

    def money(cents)
      ActiveSupport::NumberHelper.number_to_currency(BigDecimal(cents) / 100)
    end
  end
end

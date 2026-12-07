# frozen_string_literal: true

require "ostruct"

module Commerce
  class RefundCreator
    class RefundError < StandardError; end
    # An event-cancellation refund that must wait: an open dispute
    # (reason :dispute) or another refund still pending on the order
    # (:pending_refund). Nothing was sent to the provider.
    class RefundWaiting < RefundError
      attr_reader :reason

      def initialize(reason)
        @reason = reason
        super(reason == :dispute ? "Waiting for dispute resolution" : "Waiting for an existing refund")
      end
    end
    # A pass-night share no longer matches the pass (refunded, cancelled or
    # its line used since it was planned). Nothing was reserved or sent.
    class PassShareChanged < RefundError; end
    CANCELLATION_REASONS = ["event_cancelled", "event_cancelled_pass_night"].freeze
    # Stripe may prune POST identities after 24 hours. Leave a margin and
    # never create a second operation merely because reconciliation found none.
    PROVIDER_REPLAY_WINDOW = 23.hours
    # Recorded for the same payment when expiry tried to cancel a PaymentIntent
    # that had already succeeded. Settled by the late-capture refund.
    LATE_CAPTURE_COMPANION_CODES = %w[provider_payment_cancel_failed].freeze

    def self.call(**)
      new(**).call
    end

    # Provider IDs are durable. Metadata can recover an unacknowledged
    # reservation, but cannot rename one that already has an operation ID.
    def self.provider_binding_conflict?(refund, provider_id)
      provider_id.present? && refund.provider_refund_id.present? && refund.provider_refund_id != provider_id
    end

    def self.find_provider_operation(payment:, provider_refund:)
      intent = provider_refund.respond_to?(:payment_intent) ? provider_refund.payment_intent : nil
      if intent.present? && intent != payment.provider_payment_id
        raise RefundError, "Provider refund belongs to another payment intent"
      end
      provider_id = provider_refund.respond_to?(:id) ? provider_refund.id : nil
      refund = Refund.find_by(provider: "stripe", provider_refund_id: provider_id) if provider_id.present?
      if refund.nil? && provider_id.present?
        refund = ExternalRefundRecovery.restore_historical_identity!(payment: payment, provider_id: provider_id)
      end
      # An inbound row keyed by this provider refund whose finalization was
      # refused or interrupted (an older release's order-wide total, A1-R1
      # recheck blocker 1): the key is the provider ID, an exact identity.
      if refund.nil? && provider_id.present?
        refund = Refund.find_by(provider: "stripe", idempotency_key: "provider:stripe:refund:#{provider_id}", provider_refund_id: nil)
      end
      if refund
        raise RefundError, "Provider refund belongs to another payment" unless refund.payment_id == payment.id

        return refund
      end
      metadata = provider_refund.respond_to?(:metadata) ? provider_refund.metadata.to_h.stringify_keys : {}
      key = metadata["hafapass_refund_key"]
      return if key.blank?

      refund = Refund.find_by(provider: "stripe", idempotency_key: key)
      return unless refund
      raise RefundError, "Provider refund metadata belongs to another payment" unless refund.payment_id == payment.id
      return if provider_binding_conflict?(refund, provider_id)

      refund
    end

    # identity_verified: the caller found provider_refund by this row's own
    # key (StripeService.find_refund with no amount or date) or by its
    # provider ID, so it is this operation's refund (A1-R1 review finding 4).
    def self.reconcile_refund!(refund:, provider_refund:, identity_verified: false)
      creator = new(order: refund.order, reason: refund.reason, idempotency_key: refund.idempotency_key,
        provider_refund: provider_refund)
      creator.instance_variable_set(:@identity_verified_refund_id, refund.id) if identity_verified
      creator.send(:finalize_refund!, refund, provider_refund)
    end

    # Replays the sale effects of a succeeded refund whose payment has since
    # been proven to own the sale (SaleEffectHold.release!, which holds the
    # refund prefix). The refund and the payment were recorded already.
    def self.apply_held_sale_effects!(refund)
      refund.lock!
      creator = new(order: refund.order, reason: refund.reason, idempotency_key: refund.idempotency_key)
      observation = OpenStruct.new(id: refund.provider_refund_id, status: "succeeded", amount: refund.amount_cents,
        currency: refund.currency)
      creator.send(:apply_sale_effects!, refund, observation)
    end

    PAID_OUT_MESSAGE = "This event has already been paid out. Contact HåfaPass support to refund this order."
    FREE_PAID_OUT_MESSAGE = "This event has already been paid out. Contact HåfaPass support to cancel these tickets."
    DISPUTE_MESSAGE = "Contact support about the payment dispute before continuing."
    # A distinct second payment on a fulfilled order (payment-scope
    # never-fulfilled capture). The order-wide refund path never sends money
    # for it; its per-payment repayment is a later A1 tranche.
    ISOLATED_PAYMENT_MESSAGE = "This payment is a second payment on a fulfilled order. " \
      "HåfaPass returns it to the buyer separately; contact support."

    # What can still be returned on one captured payment: the smaller of the
    # order's and the payment's remaining balance, with pending refunds counted.
    # A payment-scope never-fulfilled capture is limited by its own ledger only,
    # and never counts toward the sale's balance.
    def self.remaining_cents(order:, payment:)
      payment_remaining = payment.amount_cents - payment.refunds.where(status: [:pending, :succeeded]).sum(:amount_cents)
      return payment_remaining if UnfulfilledCapture.isolated_payment?(payment.id)

      order_remaining = if Payment.live_or_legacy_capture.where(id: payment.id).exists?
        live_payments = order.payments.merge(Payment.live_or_legacy_capture).excluding_isolated_captures
        live_payments = live_payments.where(id: order.fulfilled_by_payment_id) if order.fulfilled_by_payment_id
        live_refunds = order.refunds.where(payment_id: live_payments.select(:id), status: [:pending, :succeeded]).sum(:amount_cents)
        [[order.total_cents, live_payments.sum(:amount_cents)].min - live_refunds, 0].max
      else
        order.refundable_cents
      end
      [order_remaining, payment_remaining].min
    end

    def initialize(order:, amount_cents: nil, reason: nil, requested_by: nil, idempotency_key: nil,
      provider_refund: nil, tickets: nil, payment: nil, cash_return: nil, manual_card_return: nil,
      organizer_initiated: false, admin_initiated: false, preserve_tickets: false, repayment_source: nil, pass_night: nil)
      @order = order
      @requested_amount_cents = amount_cents&.to_i
      @reason = reason
      @requested_by = requested_by
      @idempotency_key = idempotency_key.presence || "refund:order:#{order.id}:#{SecureRandom.uuid}"
      @caller_key = idempotency_key.presence
      @provider_refund = provider_refund
      @tickets = tickets.nil? ? nil : Array(tickets).compact
      @captured_payment = payment
      @cash_return = cash_return
      @manual_card_return = manual_card_return
      @organizer_initiated = organizer_initiated
      @admin_initiated = admin_initiated
      @preserve_tickets = preserve_tickets
      @repayment_source = repayment_source
      # A cancelled included night's pro-rated pass refund (Passes::NightRefunds):
      # { event_id:, shares: { pass ticket id => cents }, final: true/false }.
      @pass_night = pass_night && { event_id: pass_night.fetch(:event_id).to_i,
        shares: pass_night.fetch(:shares).to_h { |ticket_id, cents| [ticket_id.to_i, cents.to_i] }.sort.to_h,
        final: pass_night.fetch(:final, false) == true }
    end

    def call
      AuditContext.set(fail_open: provider_refund.present? || AuditContext.fail_open) { execute_refund }
    end

    def execute_refund
      return record_manual_return! if cash_return || manual_card_return

      refund = reserve_refund!
      return refund unless refund.pending?
      return refund if refund.provider_refund_id.present? && !provider_refund
      return refund if !provider_refund && !provider_submission_allowed?(refund)

      response = if !provider_refund && (refund.failure_code == "provider_result_unknown" || @replayed_refund)
        recover_provider_refund(refund)
      end
      if !response && !provider_refund && !provider_submission_allowed?(refund, mark_unknown: true)
        evaluate_later!(refund)
        return refund.reload
      end
      response ||= submit_provider_refund(refund)
      # The response to this row's own POST, or a lookup by its own key, is
      # this operation's refund.
      @identity_verified_refund_id = refund.id unless provider_refund
      finalize_refund!(refund, response)
    rescue Stripe::InvalidRequestError, Stripe::CardError, StripeService::PaymentError => e
      fail_refund!(refund, "provider_error", e.message, provider_error_code: e.respond_to?(:code) ? e.code : nil)
      evaluate_later!(refund)
      raise RefundError, "Refund provider rejected the request"
    rescue Stripe::StripeError, IOError, Timeout::Error => e
      mark_unknown!(refund, "provider_result_unknown", e.message)
      evaluate_later!(refund)
      raise RefundError, "Refund provider result is unknown; retry with the same idempotency key"
    end

    # The evaluator needs the order lock; these outcomes were recorded after
    # the HTTP call, outside it.
    def evaluate_later!(refund)
      return unless refund&.payment_id && UnfulfilledCapture.exists?(payment_id: refund.payment_id)

      NeverFulfilledResolutionJob.perform_later(refund.payment_id, "refund_#{refund.reload.status}")
    end

    private :execute_refund, :evaluate_later!

    private

    attr_reader :order, :requested_amount_cents, :reason, :requested_by, :idempotency_key, :provider_refund, :tickets, :captured_payment, :cash_return, :manual_card_return

    # An operator records money already returned through cash or a separate
    # card provider. This method never sends money. Keep the evidence,
    # allocations and ticket changes in one recoverable transaction.
    def record_manual_return!
      validate_cash_return!
      Order.transaction do
        refund = reserve_refund!
        next refund unless refund.pending?

        response = OpenStruct.new(id: "#{manual_card_return ? 'manual_card_return' : 'cash_return'}_#{refund.id}", status: "succeeded",
          amount: refund.amount_cents, currency: refund.currency)
        finalize_refund!(refund, response)
      end
    end

    def validate_cash_return!
      evidence_data = manual_card_return || cash_return
      unless evidence_data.is_a?(Hash) && requested_by&.persisted? && reason.present? && provider_refund.nil? &&
          !(cash_return && manual_card_return)
        raise RefundError, "Manual return requires an actor, reason, reference and returned_at timestamp"
      end
      evidence = evidence_data.stringify_keys
      reference = evidence["reference"].to_s.strip
      timestamp = evidence["returned_at"].to_s
      raise ArgumentError unless timestamp.match?(/(?:Z|[+-]\d{2}:\d{2})\z/i)

      returned_at = Time.iso8601(timestamp)
      unless reference.present? && reference.length <= 255 && returned_at <= Time.current && returned_at >= order.created_at
        raise RefundError, "Cash return reference or timestamp is invalid"
      end
      @cash_return_evidence = { "reference" => reference, "returned_at" => returned_at.utc.iso8601(6),
        "recorded_by_user_id" => requested_by.id, "cash_custodian" => "organizer" }
      @cash_return_evidence.delete("cash_custodian") if manual_card_return
    rescue ArgumentError
      raise RefundError, "Cash return timestamp must be ISO 8601 with an offset"
    end

    def reserve_refund!
      existing = order.refunds.find_by(idempotency_key: idempotency_key)
      return validate_replay!(existing) if existing

      Order.transaction do
        order.event.organization.lock!("FOR NO KEY UPDATE")
        order.event.lock!
        order.lock!
        existing = order.refunds.find_by(idempotency_key: idempotency_key)
        next validate_replay!(existing) if existing
        # A fenced payment (design §6, §10.1) is returned only through a
        # repayment operation: one workflow for every outbound entry point.
        if (fenced = outbound_fenced_payment)
          # The same caller request again is a replay of what it reserved.
          replayed = BuyerRepayment.request_refund(idempotency_key)
          next validate_replay!(replayed) if replayed && replayed.payment_id == fenced.id
          raise RefundError, "HåfaPass returns this payment to the buyer separately" if @pass_night

          next reserve_repayment!(fenced)
        end
        isolated = captured_payment.present? && UnfulfilledCapture.isolated_payment?(captured_payment.id)
        # Money already returned by the provider on an isolated payment is
        # always recorded, whatever the sale's own status is now.
        raise RefundError, ISOLATED_PAYMENT_MESSAGE if isolated && (provider_refund.nil? || !tickets.nil?)
        # The same holds for any classified payment: a provider fact is gross
        # return evidence and is never refused because the outbound balance is
        # exhausted (design §7.3). Its posting separates applied from excess.
        inbound_classified = inbound_classified_return?
        # The buyer's whole refund got there first: the night's share is covered.
        if @pass_night && !(order.completed? || order.partially_refunded?)
          raise PassShareChanged, "The pass order was refunded since"
        end
        unless isolated || inbound_classified || order.completed? || order.partially_refunded? || refundable_late_capture?
          raise RefundError, "Only completed or partially refunded orders can be refunded"
        end
        # Checked under the organization and event locks that payout creation
        # also takes. Once payout money is reserved or sent, an organizer card
        # refund would come out of the platform's balance; support handles it.
        # Organizers keep door cash, so cash returns stay theirs to record.
        raise RefundError, PAID_OUT_MESSAGE if @organizer_initiated && order.payment_method != "door_cash" && order.event.paid_out_to_organizer?

        ensure_financial_review_resolved! unless provider_refund
        raise RefundError, DISPUTE_MESSAGE if organizer_ticket_selection? && order.ticket_access_blocked?
        # A dispute opened, or another refund reserved, after the cancellation
        # job planned this amount: wait instead of sending it.
        if !provider_refund && CANCELLATION_REASONS.include?(reason)
          raise RefundWaiting.new(:dispute) if open_sale_dispute?
          raise RefundWaiting.new(:pending_refund) if @pass_night && sale_scope(order.refunds.pending).exists?
        end

        selected_tickets = lock_selected_tickets!
        captured = order.payments.where(status: [:succeeded, :partially_refunded]).excluding_isolated_captures.order(:id).to_a
        if captured_payment.nil? && captured.many?
          raise RefundError, "Multiple captured payments require finance reconciliation before a refund"
        end
        payment = captured_payment || captured.first
        unless payment && payment.order_id == order.id &&
            (payment.succeeded? || payment.partially_refunded? || (inbound_classified && payment.refunded?))
          raise RefundError, "A captured payment is required for a refund"
        end
        if cash_return || manual_card_return
          if cash_return && !(payment.provider == "door_cash" && order.payment_method == "door_cash")
            raise RefundError, "Cash return recording requires an organizer-collected cash payment"
          end
          if manual_card_return && (payment.provider == "stripe" || payment.provider == "door_cash" ||
              order.payment_method != "door_card")
            raise RefundError, "Manual card return requires a captured non-Stripe door-card payment"
          end
        elsif payment.provider != "stripe" || payment.provider_payment_id.blank?
          raise RefundError, "Automated refunds are not supported for this payment provider"
        end
        if Rails.env.production? && (payment.provider_payment_id.to_s.start_with?("sim_") || payment.provider_payload["simulated"] == true)
          raise RefundError, "Simulated payments cannot be refunded in production"
        end
        remaining = self.class.remaining_cents(order: order, payment: payment)
        amount = requested_amount_cents || selected_tickets&.sum(&:refundable_cents) || remaining
        if selected_tickets && requested_amount_cents && requested_amount_cents != selected_tickets.sum(&:refundable_cents)
          raise RefundError, "Ticket refunds must match the selected ticket value"
        end
        raise RefundError, "Refund amount must be positive" unless amount.positive?
        if amount > remaining && !inbound_classified
          # Another refund lowered the balance after the pass share was planned:
          # the job plans the share again, capped by what is left.
          raise PassShareChanged, "The order balance changed since the pass share was planned" if @pass_night

          raise RefundError, "Refund amount exceeds refundable balance"
        end
        if @preserve_tickets
          if requested_amount_cents.nil? || selected_tickets
            raise RefundError, "Enter a custom amount to keep all tickets active"
          end
          if amount >= order.refundable_cents
            raise RefundError, "Choose Full order refund to return the whole remaining balance"
          end
        end
        validate_selected_allocations!(selected_tickets) if selected_tickets
        validate_pass_night!(amount) if @pass_night

        refund = order.refunds.create!(
          payment: payment,
          requested_by: requested_by,
          provider: payment.provider,
          idempotency_key: idempotency_key,
          amount_cents: amount,
          currency: order.currency,
          status: :pending,
          reason: reason,
          provider_payload: reservation_payload
        )
        selected_tickets&.each do |ticket|
          refund.refund_tickets.create!(ticket: ticket, amount_cents: ticket.refundable_cents)
        end
        audit_refund!(refund, "requested", outcome: "requested")
        refund
      end
    rescue ActiveRecord::RecordNotUnique
      existing = order.refunds.find_by(idempotency_key: idempotency_key)
      return validate_replay!(existing) if existing

      raise RefundError, "A selected ticket already has a refund"
    rescue ActiveRecord::RecordInvalid => e
      existing = order.refunds.find_by(idempotency_key: idempotency_key)
      return validate_replay!(existing) if existing
      if e.record.is_a?(RefundTicket) && e.record.errors[:ticket_id].any?
        raise RefundError, "A selected ticket already has a refund"
      end
      if organizer_ticket_selection? && e.record.is_a?(Refund) && e.record.errors[:idempotency_key].any?
        raise RefundError, "Idempotency-Key was already used for a different refund request"
      end

      raise
    end

    def organizer_ticket_selection?
      @organizer_initiated && !tickets.nil?
    end

    # The payment an outbound request would refund, when the repayment fence
    # covers it. Inbound provider facts and manual returns are never fenced.
    def outbound_fenced_payment
      return if provider_refund || cash_return || manual_card_return

      payment = captured_payment ||
        order.payments.where(status: [:succeeded, :partially_refunded]).excluding_isolated_captures.order(:id).to_a
          .then { |captured| captured.first if captured.one? }
      payment if payment && payment.order_id == order.id && BuyerRepayment.fenced_payment?(payment)
    end

    def reserve_repayment!(payment)
      raise RefundError, "Tickets on this payment cannot be selected; HåfaPass returns it to the buyer" unless tickets.nil?
      raise RefundError, "Choose Full order refund for this payment" if @preserve_tickets

      source = @repayment_source || (@admin_initiated ? "admin_order_refund" : "automatic")
      refund = BuyerRepayment.reserve!(order: order, payment: payment, source: source, requested_by: requested_by,
        amount_cents: requested_amount_cents, reason: reason, organizer_initiated: @organizer_initiated,
        request_key: @caller_key)
      # An existing operation is a retry: look it up by its key before any send.
      @replayed_refund = true unless refund.previously_new_record?
      refund
    end

    # A provider-reported refund (webhook or ExternalRefundRecovery) of a
    # classified never-fulfilled payment, or of any payment the repayment
    # fence covers, with no ticket selection. The provider fact is recorded
    # first, outside the outbound balance and review checks (design §7.3).
    def inbound_classified_return?
      provider_refund.present? && tickets.nil? && captured_payment.present? && captured_payment.order_id == order.id &&
        (UnfulfilledCapture.exists?(payment_id: captured_payment.id) || BuyerRepayment.fenced_payment?(captured_payment))
    end

    def reservation_payload
      payload = organizer_ticket_selection? ? { organizer_ticket_selection: true } : {}
      payload[:preserve_tickets] = true if @preserve_tickets
      if @pass_night
        payload[:pass_night] = { event_id: @pass_night[:event_id], shares: @pass_night[:shares].transform_keys(&:to_s) }
        # The pass keeps its other nights unless this was its last one.
        payload[:preserve_tickets] = true unless @pass_night[:final]
      end
      if cash_return || manual_card_return
        payload[:manual_record] = true
        payload[manual_card_return ? :manual_card_return : :cash_return] = @cash_return_evidence
      end
      payload
    end

    def provider_submission_allowed?(refund, mark_unknown: false)
      Refund.transaction do
        order.event.organization.lock!("FOR NO KEY UPDATE")
        order.event.lock!
        order.lock!
        refund.lock!
        return false unless refund.pending? && refund.provider_refund_id.blank?
        # A pending organizer refund reserved before the event paid out must
        # not reach the provider afterwards. Only the final gate (mark_unknown)
        # checks it, so recovering an earlier provider result still runs first.
        if mark_unknown && @organizer_initiated && order.payment_method != "door_cash" && order.event.paid_out_to_organizer?
          raise RefundError, PAID_OUT_MESSAGE
        end
        if mark_unknown && refund.organizer_ticket_selection? && order.ticket_access_blocked?
          raise RefundError, DISPUTE_MESSAGE
        end
        # The final gate before Stripe: a cancellation refund reserved before
        # a dispute opened stays reserved and unsent until it resolves, and is
        # never sent beyond what the order still holds.
        if mark_unknown && CANCELLATION_REASONS.include?(refund.reason)
          raise RefundWaiting.new(:dispute) if open_sale_dispute?
          if EventCancellationRefunds.overdrawn_cents(order).positive?
            raise RefundError, "Refunds reserved on this order exceed its payment; finance review is required"
          end
        end

        if BuyerRepayment.fenced_payment?(refund.payment_id)
          # The operation gate decides, and fails closed in A1-R1. Its own
          # availability check covers finance review for this payment.
          next true unless mark_unknown
          next false unless BuyerRepayment.gate!(refund, replayable: refund.created_at > PROVIDER_REPLAY_WINDOW.ago)

          refund.update!(failure_code: "provider_result_unknown", failure_message: "Refund provider response is pending")
          audit_refund!(refund, "submission_requested", outcome: "requested")
          next true
        end
        ensure_financial_review_resolved!
        # Persist uncertainty before leaving the locks for the external call.
        # A process crash must not make an attempted operation look unsubmitted.
        if mark_unknown
          refund.update!(failure_code: "provider_result_unknown", failure_message: "Refund provider response is pending")
          audit_refund!(refund, "submission_requested", outcome: "requested")
        end
        true
      end
    end

    def ensure_financial_review_resolved!
      late_payment = late_capture_payment
      ignored_codes = late_payment ? LateCaptureRefund::CODES : []
      # The expiry job's cancel of this same PaymentIntent fails when the
      # buyer's payment has just succeeded; that failure is the late capture
      # itself, not a separate money question, so it must not block repaying it.
      payment_codes = late_payment ? { late_payment.id => LATE_CAPTURE_COMPANION_CODES } : {}
      return unless RefundSafety.finance_review_required?(order, except_codes: ignored_codes,
        except_payment_codes: payment_codes)

      raise RefundError, "Refund needs finance review; contact support before submitting another request"
    end

    # A verified late capture is money owed back, never a new fulfillment.
    # Require the released, unfulfilled reservation and the exact captured sum.
    def refundable_late_capture?
      late_capture_payment.present?
    end

    def late_capture_payment
      return unless order.cancelled? || order.expired? || order.partially_refunded?
      return if order.completed_at.present? || order.tickets.exists?
      return if order.inventory_holds.where.not(status: [:released, :expired]).exists? ||
        order.catalog_item_holds.where.not(status: [:released, :expired]).exists?

      captures = order.payments.where(status: [:succeeded, :partially_refunded])
      payment = captured_payment || (captures.sole if captures.count == 1)
      return unless payment && payment.order_id == order.id && payment.provider == "stripe" &&
        %w[test live].include?(payment.provider_environment) && payment.succeeded_at.present? &&
        payment.amount_cents == order.total_cents && payment.currency == order.currency &&
        ReconciliationException.where(order: order, payment: payment, code: LateCaptureRefund::CODES).exists?

      payment
    end

    def lock_selected_tickets!
      return if tickets.nil?
      raise RefundError, "At least one ticket is required" if tickets.empty?

      requested_ids = tickets.map(&:id).uniq
      # Lock selected tickets and any pass child tickets together in strict
      # ascending ticket.id order (never locking night events).
      locked_tickets = order.tickets
        .where(id: requested_ids)
        .or(order.tickets.where(parent_ticket_id: requested_ids))
        .includes(:ticket_type)
        .order(:id)
        .lock
        .to_a
      selected = locked_tickets.select { |ticket| requested_ids.include?(ticket.id) }
      raise RefundError, "Ticket not found for this order" unless selected.length == requested_ids.length
      children_by_parent = locked_tickets.select(&:pass_child?).group_by(&:parent_ticket_id)
      if organizer_ticket_selection?
        selected.each do |ticket|
          blocked = OrganizerRefundOptions.ticket_unavailable_reason(order, ticket,
            children: children_by_parent.fetch(ticket.id, []), refund_pending: ticket.refund_pending?, amount: ticket.refundable_cents)
          raise RefundError, blocked if blocked
        end
        return selected
      end

      if selected.any?(&:pass_child?)
        raise RefundError, "Refund the parent pass instead of a single night"
      end
      if selected.any? { |ticket| ticket.pass_parent? && (ticket.previously_admitted? || Array(children_by_parent[ticket.id]).any?(&:previously_admitted?)) }
        raise RefundError, "Pass has already been used on one or more nights; use an organizer custom-amount refund or contact support"
      end
      raise RefundError, "Only unused active tickets can be refunded" if selected.any? { |ticket| ticket.cancelled? || ticket.transferred? || ticket.checked_in? }
      # An accepted transfer leaves the ticket issued with a new holder (the
      # `transferred` status is never set). Only an event cancellation or an
      # administrator's decision may refund the buyer for a ticket that now
      # belongs to someone else.
      if !@admin_initiated && !reason.to_s.start_with?("event_cancel") && selected.any? { |ticket| ticket.transferred_away_from?(order) }
        raise RefundError, "Transferred tickets are controlled by their current holder"
      end
      if RefundTicket.active.where(ticket_id: selected.map(&:id)).exists?
        raise RefundError, "A selected ticket already has a refund"
      end

      selected
    end

    # Under the organization, event and order locks: each share is for an
    # active pass ticket on this order and fits what is left on it after any
    # earlier night's refund, so the shares never exceed the pass price.
    def validate_pass_night!(amount)
      raise RefundError, "A pass refund cannot also select tickets" unless tickets.nil?

      shares = @pass_night[:shares]
      raise RefundError, "Pass refund must match its pass shares" unless shares.any? && shares.values.all?(&:positive?) &&
        shares.values.sum == amount
      locked = order.tickets.where(id: shares.keys).includes(:ticket_type, :order_item, :inventory_retention).order(:id).lock.to_a
      raise PassShareChanged, "Pass was refunded or cancelled since" unless locked.length == shares.length && locked.all?(&:pass_parent?)

      refund_tickets = Passes::NightRefunds.refund_tickets_for(locked)
      states = locked.map { |ticket| Passes::NightRefunds.parent_state(ticket, refund_tickets) }
      raise RefundWaiting.new(:pending_refund) if states.include?(:refund_pending)
      raise PassShareChanged, "Pass was refunded or cancelled since" unless states.all?(:active)
      if locked.any? { |ticket| shares.fetch(ticket.id) > ticket.refundable_cents }
        raise PassShareChanged, "Pass refund exceeds what is left on the pass"
      end
      # Never reserve more than the pass line can record (Commerce::LineLedger).
      locked.group_by(&:order_item).each do |line, line_tickets|
        if line.nil? || line_tickets.sum { |ticket| shares.fetch(ticket.id) } > LineLedger.capacity(line)
          raise PassShareChanged, "Pass refund exceeds what is left on the pass line"
        end
      end
    end

    # As EventCancellationRefundJob reads them: the sale's own payments, and
    # in production only live captures.
    def open_sale_dispute?
      sale_scope(order.disputes.open).exists?
    end

    def sale_scope(scope)
      scope = scope.excluding_isolated_payments.excluding_repayment_fenced
      return scope unless Rails.env.production?

      scope.where(payment_id: Payment.live_or_legacy_capture.where(order_id: order.id).select(:id))
    end

    def validate_selected_allocations!(selected)
      selected.group_by(&:order_item).each do |item, item_tickets|
        successful = RefundItem.joins(:refund)
          .where(order_item: item, refunds: { status: Refund.statuses[:succeeded] })
        remaining = item.organizer_proceeds_cents + item.fee_cents + item.organizer_fee_cents + item.tax_cents -
          successful.sum(:amount_cents)
        raise RefundError, "Selected tickets exceed the remaining item balance" if item_tickets.sum(&:refundable_cents) > remaining
      end
    end

    def submit_provider_refund(refund)
      return provider_refund if provider_refund

      payment = refund.payment
      unless payment&.provider == "stripe" && payment.provider_payment_id.present?
        raise RefundError, "Automated refunds are not supported for this payment provider"
      end
      StripeService.refund_payment(
        payment.provider_payment_id,
        amount_cents: refund.amount_cents,
        reason: refund.reason,
        idempotency_key: refund.idempotency_key,
        payment: payment
      )
    rescue Stripe::InvalidRequestError, Stripe::CardError, StripeService::PaymentError
      raise
    rescue StandardError => e
      mark_unknown!(refund, "provider_result_unknown", e.message)
      Sentry.capture_exception(e)
      raise RefundError, "Refund provider result is unknown; retry with the same idempotency key"
    end

    def recover_provider_refund(refund)
      response = StripeService.find_refund(refund.payment.provider_payment_id, idempotency_key: refund.idempotency_key, payment: refund.payment)
      return response if response
      return if refund.created_at > PROVIDER_REPLAY_WINDOW.ago

      mark_unknown!(refund, "provider_result_unknown", "Provider replay window expired without a matching refund")
      raise RefundError, "Refund provider result is unknown; finance must reconcile before another submission"
    rescue RefundError
      raise
    rescue StandardError => e
      mark_unknown!(refund, "provider_result_unknown", e.message)
      Sentry.capture_exception(e)
      raise RefundError, "Refund provider result is unknown; provider lookup failed, reconcile before retrying"
    end

    def validate_replay!(refund)
      if (@organizer_initiated && tickets.nil? && refund.refund_tickets.exists?) ||
          (@preserve_tickets && refund.pending? && !refund.preserves_tickets?) ||
          (@pass_night && (refund.pass_night_shares != @pass_night[:shares] ||
            refund.pass_night["event_id"].to_i != @pass_night[:event_id]))
        raise RefundError, "Idempotency-Key was already used for a different refund request"
      end
      unless (requested_amount_cents.nil? || requested_amount_cents == refund.amount_cents) &&
          (tickets.nil? || tickets.map(&:id).sort == refund.refund_tickets.pluck(:ticket_id).sort) &&
          (!cash_return || (refund.provider == "door_cash" && refund.provider_payload["cash_return"] == @cash_return_evidence)) &&
          (!manual_card_return || (refund.provider != "stripe" && refund.provider != "door_cash" &&
            refund.provider_payload["manual_card_return"] == @cash_return_evidence))
        raise RefundError, "Idempotency-Key was already used for a different refund request"
      end
      @replayed_refund = true
      refund
    end

    def fail_refund!(refund, code, message, status: :failed, provider_error_code: nil)
      return unless refund

      refund.with_lock do
        return refund if refund.succeeded?

        refund.refund_tickets.update_all(released_at: Time.current)
        payload = refund.provider_payload
        payload = payload.merge("provider_error_code" => provider_error_code.to_s) if provider_error_code.present?
        refund.update!(status: status, failed_at: Time.current, failure_code: code, failure_message: message,
          provider_payload: payload)
        audit_refund!(refund, "failed", outcome: "failed", source: "provider")
      end
    end

    def mark_unknown!(refund, code, message)
      return unless refund

      refund.with_lock do
        return refund unless refund.pending?

        refund.update!(failure_code: code, failure_message: message)
        BuyerRepayment.record_unknown!(refund)
        audit_refund!(refund, "unknown", outcome: "unknown", source: "provider")
      end
    end

    def audit_refund!(refund, action, outcome:, source: nil, observation: nil)
      options = {}
      options[:source] = source || "provider" if source || provider_refund
      observed = {}
      { id: :id, status: :status, amount_cents: :amount, currency: :currency }.each do |key, attribute|
        observed[key] = observation.public_send(attribute) if observation&.respond_to?(attribute)
      end
      snapshot = refund.attributes.slice("status", "provider_refund_id", "failure_code")
      fingerprint = Digest::SHA256.hexdigest(JSON.generate([snapshot, observed]))
      AuditLogger.record!(action: "refund.#{action}", auditable: refund, actor: requested_by,
        organization: refund.order.event.organization, event: refund.order.event,
        outcome: outcome, deduplication_key: "refund:#{refund.id}:#{action}:#{fingerprint}",
        after_data: snapshot,
        metadata: { order_id: refund.order_id, payment_id: refund.payment_id,
          amount_cents: refund.amount_cents, currency: refund.currency,
          provider_observation: observed,
          manual_record: cash_return.present? || manual_card_return.present? }, **options)
    end

    def finalize_refund!(refund, provider_refund)
      AuditContext.set(fail_open: !(cash_return || manual_card_return)) do
        finalize_observed_refund!(refund, provider_refund)
      end
    end

    def finalize_observed_refund!(refund, provider_refund)
      full_refund = false
      validation_error = nil
      provider_status = provider_refund.respond_to?(:status) ? provider_refund.status.to_s : ""

      Refund.transaction do
        refund.order.event.organization.lock!("FOR NO KEY UPDATE")
        refund.order.event.lock!
        refund.order.lock!
        refund.lock!
        incoming_id = provider_refund.respond_to?(:id) ? provider_refund.id : nil
        owner = if incoming_id.present? && refund.provider == "stripe" && refund.payment
          self.class.find_provider_operation(payment: refund.payment, provider_refund: provider_refund)
        end
        if self.class.provider_binding_conflict?(refund, incoming_id) || (owner && owner.id != refund.id)
          ReconciliationException.create!(order: refund.order, payment: refund.payment,
            code: "refund_operation_mismatch", details: { provider_refund_id: incoming_id,
              acknowledged_provider_refund_id: refund.provider_refund_id, bound_refund_id: owner&.id })
          audit_refund!(refund, "provider_result_conflict", outcome: "unknown", source: "provider", observation: provider_refund)
          validation_error = "Refund provider identity differs from the acknowledged operation; finance review is required"
          next
        end
        # A fenced payment's outbound row is bound to a provider refund only
        # by exact identity: the provider ID, the row's own metadata key, or
        # the inbound record's own provider key. Never by amount and date
        # (A1-R1 review finding 4); the database refuses any other binding.
        exact_identity = incoming_id.present? && (owner&.id == refund.id || @identity_verified_refund_id == refund.id ||
          refund.idempotency_key == "provider:stripe:refund:#{incoming_id}")
        if incoming_id.present? && refund.provider_refund_id.blank? && !exact_identity &&
            BuyerRepayment.fenced_payment?(refund.payment_id)
          ReconciliationException.create!(order: refund.order, payment: refund.payment,
            code: "refund_operation_mismatch", details: { provider_refund_id: incoming_id, refund_id: refund.id,
              reason: "identity_unproven" })
          audit_refund!(refund, "provider_result_conflict", outcome: "unknown", source: "provider", observation: provider_refund)
          validation_error = "Stripe's refund does not carry this request's identity; finance review is required"
          next
        end
        # A webhook can finish this operation while the original POST is still
        # in flight. Re-read every terminal state under the same locks before
        # touching its released ticket reservations or financial allocations.
        if refund.succeeded? || refund.failed? || refund.cancelled?
          contradictory = (refund.succeeded? && %w[failed canceled cancelled].include?(provider_status)) ||
            (!refund.succeeded? && provider_status == "succeeded")
          if contradictory
            ReconciliationException.create!(order: refund.order, payment: refund.payment,
              code: "refund_terminal_status_conflict")
            audit_refund!(refund, "provider_result_conflict", outcome: "unknown", source: "provider", observation: provider_refund)
          end
          return refund
        end

        unless %w[succeeded pending requires_action failed canceled cancelled].include?(provider_status) && provider_refund.respond_to?(:id) && provider_refund.id.present?
          mark_unknown!(refund, "provider_result_unknown", "Refund response is incomplete")
          validation_error = "Refund provider result is unknown; reconcile before retrying"
          next
        end

        if (provider_refund.respond_to?(:amount) && provider_refund.amount.to_i != refund.amount_cents) ||
            (provider_refund.respond_to?(:currency) && provider_refund.currency.to_s.downcase != refund.currency)
          mark_unknown!(refund, "provider_result_mismatch", "Refund response does not match the reservation")
          ReconciliationException.create!(order: refund.order, payment: refund.payment, code: "refund_operation_mismatch")
          validation_error = "Refund provider result does not match the reservation; reconcile before retrying"
          next
        end

        bind = lambda do
          refund.update!(
            provider_refund_id: provider_refund.id,
            provider_payload: refund.provider_payload.merge("status" => provider_status),
            failure_code: nil,
            failure_message: nil,
            status: :pending
          )
        end
        exact_identity ? FinancialIntegrity.with_evidence(:refund_identity, refund.id, &bind) : bind.call
        if %w[failed canceled cancelled].include?(provider_status)
          fail_refund!(refund, "provider_#{provider_status}", "Provider refund #{provider_status}",
            status: provider_status == "failed" ? :failed : :cancelled)
          # A failure returns no money but ends what was in flight (§7.1).
          NeverFulfilledResolution.evaluate_payment!(refund.payment_id, trigger: "refund_failed", actor: requested_by)
          return refund.reload
        end
        unless provider_status == "succeeded"
          audit_refund!(refund, "pending", outcome: "requested", source: "provider", observation: provider_refund)
          return refund.reload
        end

        refund.update!(status: :succeeded, succeeded_at: Time.current, failure_code: nil, failure_message: nil)
        if UnfulfilledCapture.isolated_payment?(refund.payment_id)
          finalize_isolated_payment_refund!(refund, provider_refund)
          next
        end
        # The provider fact is recorded; the sale changes only from a payment
        # that positively owns it (A1-R1 review finding 1).
        unless SaleEffectHold.owner?(refund.payment_id)
          hold_sale_effects!(refund, provider_refund)
          next
        end
        full_refund = apply_sale_effects!(refund, provider_refund)
      end

      raise RefundError, validation_error if validation_error

      if !refund.preserves_tickets? && (full_refund || refund.refund_tickets.any?)
        refund.order.event.notify_waitlist_if_available
      end
      refund.reload
    end

    # Everything a succeeded refund does to the sale it belongs to. Caller
    # holds organization -> event -> order -> refund. Returns whether the
    # sale is now fully refunded. Only for a payment that owns the sale.
    def apply_sale_effects!(refund, provider_refund)
      allocate_items!(refund)
      BuyerReturnPostings.record_refund!(refund)
      record_promoter_commission_reversal!(refund)

      # Only the sale's own payment's refunds count, as the database requires
      # (orders_sale_refund_aggregate): a refund on another payment never
      # makes this sale fully refunded.
      succeeded_refunds = refund.order.refunds.succeeded.on_sale.owned_by_sale
      if Payment.live_or_legacy_capture.where(id: refund.payment_id).exists?
        succeeded_refunds = succeeded_refunds.where(payment_id: refund.order.payments.merge(Payment.live_or_legacy_capture).select(:id))
      end
      succeeded_total = succeeded_refunds.sum(:amount_cents)
      full_refund = succeeded_total >= refund.order.total_cents
      # A ticket-selected refund can reach the order total when the rest
      # are free. A transferred ticket left with its new holder must still
      # admit them and hear about later changes, so the order stays
      # partially refunded (a refunded order no longer fulfils tickets).
      retained_transfer = full_refund && refund.refund_tickets.any? &&
        refund.order.tickets.where.not(status: :cancelled).where.not(id: refund.refund_tickets.select(:ticket_id))
          .any? { |ticket| ticket.transferred_away_from?(refund.order) }
      order_refunded = full_refund && !retained_transfer && !tickets_remain_after_refund?(refund)
      refund.order.update!(
        status: order_refunded ? :refunded : :partially_refunded,
        # Only a classified payment's inbound refunds can exceed the total
        # (money returned twice); its postings keep the gross amounts.
        refund_amount_cents: [succeeded_total, refund.order.total_cents].min,
        refund_reason: reason,
        refunded_at: Time.current,
        stripe_refund_id: refund.provider == "stripe" ? provider_refund.id : refund.order.stripe_refund_id
      )
      update_payment_refund_status!(refund.payment, refund.payment.refunds.succeeded.sum(:amount_cents))
      if UnfulfilledCapture.exists?(payment_id: refund.payment_id)
        NeverFulfilledResolution.evaluate_payment!(refund.payment_id, trigger: "refund_succeeded", actor: requested_by)
      else
        resolve_repaid_late_capture!(refund)
      end
      audit_refund!(refund, "succeeded", outcome: "succeeded",
        source: cash_return || manual_card_return ? nil : "provider", observation: provider_refund)
      AuditLogger.record!(action: "order.#{order_refunded ? 'refunded' : 'partially_refunded'}",
        auditable: refund.order, actor: requested_by, organization: refund.order.event.organization,
        event: refund.order.event, outcome: "succeeded",
        deduplication_key: "order:#{refund.order_id}:refund:#{refund.id}",
        after_data: { status: refund.order.status, refund_amount_cents: succeeded_total },
        metadata: { refund_id: refund.id, amount_cents: refund.amount_cents },
        **(cash_return || manual_card_return ? {} : { source: "provider" }))
      StripeProcessingFees.require_adjustment_review!(refund.payment, reference: "refund:#{refund.provider_refund_id}")
      if refund.organizer_ticket_selection?
        release_refunded_tickets!(refund)
      elsif full_refund && !refund.preserves_tickets?
        release_fully_refunded_inventory!(refund)
      elsif refund.refund_tickets.any?
        release_refunded_tickets!(refund)
      end
      unless refund.provider == "door_cash" && refund.provider_payload["manual_record"] == true
        EmailService.send_refund_notification_async(refund.order, refund: refund)
      end
      full_refund
    end

    # A provider refund on a payment whose ownership of the sale is not
    # proven: the refund and the payment's own status are recorded, the
    # sale is not touched, and one evidence hold keeps the event's payouts
    # and finalization until SaleEffectHold.release! decides (finding 1).
    def hold_sale_effects!(refund, provider_refund)
      update_payment_refund_status!(refund.payment, refund.payment.refunds.succeeded.sum(:amount_cents))
      BuyerReturnPostings.record_refund!(refund)
      audit_refund!(refund, "succeeded", outcome: "succeeded", source: "provider", observation: provider_refund)
      StripeProcessingFees.require_adjustment_review!(refund.payment, reference: "refund:#{refund.provider_refund_id}")
      SaleEffectHold.hold!(refund, reason: refund.order.fulfilled_by_payment_id ? "not_fulfilling_payment" : "ownership_unproven")
    end

    # Payment-only finalization (design §4.3): the refund and the payment's own
    # refund status. No order status, RefundItem, ticket, inventory, promo,
    # waitlist or commission change, and no ticket-cancellation email.
    def finalize_isolated_payment_refund!(refund, provider_refund)
      update_payment_refund_status!(refund.payment, refund.payment.refunds.succeeded.sum(:amount_cents))
      BuyerReturnPostings.record_refund!(refund)
      audit_refund!(refund, "succeeded", outcome: "succeeded", source: "provider", observation: provider_refund)
      StripeProcessingFees.require_adjustment_review!(refund.payment, reference: "refund:#{refund.provider_refund_id}")
      NeverFulfilledResolution.evaluate_payment!(refund.payment_id, trigger: "refund_succeeded", actor: requested_by)
    end

    def tickets_remain_after_refund?(refund)
      return refund.order.tickets.where.not(status: :cancelled).exists? if refund.preserves_tickets?
      return false unless refund.organizer_ticket_selection?

      selected_ids = refund.refund_tickets.pluck(:ticket_id).to_set
      refund.order.tickets.where.not(status: :cancelled).any? do |ticket|
        !selected_ids.include?(ticket.id) && !selected_ids.include?(ticket.parent_ticket_id)
      end
    end

    def allocate_items!(refund)
      return allocate_selected_tickets!(refund) if refund.refund_tickets.any?
      return allocate_pass_night_shares!(refund) if refund.pass_night

      remaining = refund.amount_cents
      # Leave room on each line for pass-night shares already reserved there.
      pass_reserved = refund.order.refunds.pending.where("refunds.provider_payload ? 'pass_night'").where.not(id: refund.id).exists?
      refund.order.order_items.order(:id).each do |item|
        successful_allocations = RefundItem.joins(:refund)
          .where(order_item: item, refunds: { status: Refund.statuses[:succeeded] })
        if Payment.live_or_legacy_capture.where(id: refund.payment_id).exists?
          successful_allocations = successful_allocations.where(
            refunds: { payment_id: refund.order.payments.merge(Payment.live_or_legacy_capture).select(:id) })
        end
        organizer_remaining = item.organizer_proceeds_cents - successful_allocations.sum(:organizer_proceeds_cents)
        fee_remaining = item.fee_cents - successful_allocations.sum(:fee_cents)
        organizer_fee_remaining = item.organizer_fee_cents - successful_allocations.sum(:organizer_fee_cents)
        tax_remaining = item.tax_cents - successful_allocations.sum(:tax_cents)
        available = organizer_remaining + fee_remaining + organizer_fee_remaining + tax_remaining
        reserved_here = pass_reserved ? LineLedger.reserved_pass_night_cents(item, except_refund_id: refund.id) : 0
        if reserved_here.positive?
          # A pending pass-night share is reserved on this line: take only
          # what the buyer funded beyond it, from funded components only, so
          # the share can still be booked when Stripe confirms it.
          allocation = [remaining, LineLedger.capacity(item, except_refund_id: refund.id)].min
          next if allocation.zero?

          components = LineLedger.allocate(item, allocation)
        else
          allocation = [remaining, available].min
          next if allocation.zero?

          components = MoneyAllocator.call(allocation,
            [organizer_remaining, fee_remaining, organizer_fee_remaining, tax_remaining])
        end
        refund.refund_items.create!(
          order_item: item,
          amount_cents: allocation,
          organizer_proceeds_cents: components[0],
          fee_cents: components[1],
          organizer_fee_cents: components[2],
          tax_cents: components[3],
          quantity: 0
        )
        remaining -= allocation
        break if remaining.zero?
      end
      # A classified payment's refund may exceed what is left on its items
      # (money returned twice). RefundItems cover what fits; its return
      # posting records the gross amount and the excess (design §7.3).
      return if remaining.positive? &&
        (UnfulfilledCapture.exists?(payment_id: refund.payment_id) || BuyerRepayment.fenced_payment?(refund.payment_id))

      raise RefundError, "Refund could not be allocated to order items" unless remaining.zero?
    end

    def allocate_selected_tickets!(refund)
      refund.refund_tickets.includes(ticket: :order_item).group_by { |entry| entry.ticket.order_item }.each do |item, entries|
        allocation = entries.sum(&:amount_cents)
        successful_allocations = RefundItem.joins(:refund)
          .where(order_item: item, refunds: { status: Refund.statuses[:succeeded] })
        weights = [
          item.organizer_proceeds_cents - successful_allocations.sum(:organizer_proceeds_cents),
          item.fee_cents - successful_allocations.sum(:fee_cents),
          item.organizer_fee_cents - successful_allocations.sum(:organizer_fee_cents),
          item.tax_cents - successful_allocations.sum(:tax_cents)
        ].map { |value| [value, 0].max }
        raise RefundError, "Selected ticket refund could not be allocated" if weights.sum < allocation

        components = MoneyAllocator.call(allocation, weights)
        refund.refund_items.create!(
          order_item: item,
          amount_cents: allocation,
          organizer_proceeds_cents: components[0],
          fee_cents: components[1],
          organizer_fee_cents: components[2],
          tax_cents: components[3],
          quantity: entries.length
        )
      end
    end

    # Each pass ticket's share comes off its own order item, split across the
    # item's remaining price, fee and tax in proportion (as a cancellation
    # refund of the whole ticket would be). Tickets stay issued.
    def allocate_pass_night_shares!(refund)
      shares = refund.pass_night_shares
      tickets = refund.order.tickets.where(id: shares.keys).includes(:order_item).order(:id).to_a
      raise RefundError, "Pass refund could not be allocated to its tickets" unless tickets.length == shares.length

      tickets.group_by(&:order_item).sort_by { |item, _| item.id }.each do |item, item_tickets|
        allocation = item_tickets.sum { |ticket| shares.fetch(ticket.id) }
        # From what the buyer funded on the line, within each component's
        # remainder, never on a component with nothing left.
        components = begin
          LineLedger.allocate(item, allocation)
        rescue BoundedAllocator::OutOfBounds
          raise RefundError, "Pass refund could not be allocated to its tickets"
        end
        refund.refund_items.create!(
          order_item: item,
          amount_cents: allocation,
          organizer_proceeds_cents: components[0],
          fee_cents: components[1],
          organizer_fee_cents: components[2],
          tax_cents: components[3],
          quantity: 0
        )
      end
    end

    def update_payment_refund_status!(payment, succeeded_total)
      return unless payment

      payment.update!(status: succeeded_total >= payment.amount_cents ? :refunded : :partially_refunded)
    end

    def resolve_repaid_late_capture!(refund)
      return unless refund.payment.refunded? && refund.order.completed_at.nil? && refund.order.tickets.empty?

      ReconciliationException.open.where(order: refund.order, payment: refund.payment,
        code: LateCaptureRefund::CODES + LATE_CAPTURE_COMPANION_CODES).find_each do |issue|
        issue.resolve!
        AuditLogger.record!(action: "reconciliation_exception.resolved", auditable: issue, actor: requested_by,
          organization: refund.order.event.organization, event: refund.order.event, outcome: "succeeded",
          deduplication_key: "reconciliation_exception:#{issue.id}:resolved",
          after_data: { status: "resolved" },
          metadata: { code: issue.code, order_id: refund.order_id, payment_id: refund.payment_id, refund_id: refund.id,
            note: "Late capture repaid in full by refund #{refund.id}" })
      end
    end

    def release_fully_refunded_inventory!(refund)
      refunded_order = refund.order
      if refunded_order.completed_at.nil? && refunded_order.tickets.empty? &&
          ReconciliationException.where(order: refunded_order, payment: refund.payment,
            code: LateCaptureRefund::CODES).exists?
        return
      end
      selected_ids = refund.refund_tickets.pluck(:ticket_id)
      seen_pass_parent_ids = Set.new
      locked = refunded_order.tickets.includes(:ticket_type, :pricing_tier, :inventory_retention).order(:id).lock.to_a
      locked.each do |ticket|
        next if ticket.cancelled?
        # A ticket-selected refund can reach the order total when the rest are
        # free; it must not take back a ticket that now belongs to someone else.
        next if selected_ids.any? && selected_ids.exclude?(ticket.id) &&
          (ticket.parent_ticket_id.nil? || selected_ids.exclude?(ticket.parent_ticket_id)) &&
          ticket.transferred_away_from?(refunded_order)

        pass_parent_id = FinancialReversalInventory.pass_group_parent_id(ticket)
        next if pass_parent_id && !seen_pass_parent_ids.add?(pass_parent_id)

        FinancialReversalInventory.call(ticket: ticket, refund: refund, reason: reason)
      end
      catalog_items = refunded_order.order_items.where.not(item_kind: OrderItem.item_kinds[:ticket])
        .includes(:catalog_item, :catalog_fulfillment).order(:catalog_item_id, :id).to_a
      catalog_items.reject { |item| item.catalog_fulfillment&.fulfilled? }
        .filter_map(&:catalog_item).uniq(&:id).sort_by(&:id).each(&:lock!)
      catalog_items.each do |item|
        next if item.catalog_fulfillment&.fulfilled?

        item.catalog_item.decrement!(:quantity_sold, item.quantity)
        item.catalog_fulfillment&.cancel! unless item.catalog_fulfillment&.cancelled?
      end
    end

    def release_refunded_tickets!(refund)
      selected_ids = refund.refund_tickets.pluck(:ticket_id)
      return if selected_ids.empty?

      locked = refund.order.tickets
        .where(id: selected_ids)
        .or(refund.order.tickets.where(parent_ticket_id: selected_ids))
        .includes(:ticket_type, :pricing_tier, :inventory_retention)
        .order(:id)
        .lock
        .to_a
      locked.select { |ticket| selected_ids.include?(ticket.id) }.each do |ticket|
        FinancialReversalInventory.call(ticket: ticket, refund: refund, reason: reason)
      end
    end

    def record_promoter_commission_reversal!(refund)
      # p1.14 shared evaluator. Rereads every dependency inside this
      # transaction, writes the sale-effect journal row keyed by the refund,
      # and writes one `commission:refund:<id>` ledger row with the exact
      # cumulative target. Duplicate, out-of-order and zero-delta receipts
      # produce no new ledger row. A target below net booked flags the excess
      # on the finance-held exception without touching the ledger. A newly
      # evaluated refund that drops live excess to zero closes any open
      # `commission_over_reversed` exception so it stops gating event
      # closeout and payouts.
      return unless refund.order.referral_attribution

      result = CommissionReversal.call(order: refund.order, source: refund)
      # A replayed refund (sale-effect journal row already exists) returns
      # `applied? == true` because `effect` carries the existing journal
      # row, but it did NOT evaluate state in this call. Never retroactively
      # mutate the finance exception on a replay.
      return result if result.replayed?

      if result.applied? && result.excess?
        Commerce::CommissionReversalException.record_excess!(refund.order, result, source: refund)
      elsif result.applied?
        Commerce::CommissionReversalException.resolve_if_excess_cleared!(refund.order, source: refund)
      end
      result
    end
  end
end

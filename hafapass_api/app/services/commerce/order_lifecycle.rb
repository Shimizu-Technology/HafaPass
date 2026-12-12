# frozen_string_literal: true

require "timeout"

module Commerce
  class OrderLifecycle
    class InvalidTransition < StandardError; end
    # Raised when code holding only an order row (with_order_only_lock!) tries
    # to take the event context, which docs/LOCKING.md ranks above the order.
    class LockOrderViolation < StandardError; end
    # Expiry could not learn whether a lapsed order's payment succeeded (a
    # Stripe 429, timeout or outage). The order stays pending for the next
    # run; its holds already stopped counting at expires_at.
    class ProviderCheckUnavailable < StandardError; end
    # Expiry asks Stripe whether a lapsed order's payment already succeeded.
    # Keep it short: the expiry job works through many orders per minute.
    PROVIDER_CHECK_TIMEOUT = 5.seconds
    # After this long past expires_at, an order whose provider check still
    # fails is released anyway, so a permanently failing lookup (a revoked
    # key, a deleted intent) cannot keep it pending forever. Its payment then
    # carries the cancel follow-up, which asks Stripe again before cancelling
    # and fulfils or refunds a payment that turns out to have succeeded.
    PROVIDER_CHECK_DEFER_LIMIT = 30.minutes
    # A released order's PaymentIntent cancel. Expiry bounds each one tightly:
    # a failure is retried by ProviderCancelFollowUp, not lost.
    PROVIDER_CANCEL_TIMEOUT = 30.seconds
    EXPIRY_PROVIDER_CANCEL_TIMEOUT = 10.seconds
    ORDER_ONLY_LOCK_DEPTH = :commerce_order_only_lock_depth

    class << self
      # Match completion/failure's event -> order order before inspecting a
      # reservation. Recovery must never enter lifecycle code holding order first.
      def with_order_lock!(order)
        Passes::Locking.with_lock_retry do
          Order.transaction do
            lock_event_context!(order)
            order.lock!
            yield
          end
        end
      end

      def order_only_lock_held?
        ActiveSupport::IsolatedExecutionState[ORDER_ONLY_LOCK_DEPTH].to_i.positive?
      end

      # For code that locks or writes a row ranked above the order (the
      # organization, the event, site settings and scheduled fee changes) or
      # inserts a row referencing one (an audit with an organization: its
      # foreign key check takes KEY SHARE on the organization row, which a
      # waitlist order's cancel holds FOR UPDATE while it waits for the order).
      def refuse_inside_order_only_lock!(what)
        return unless order_only_lock_held?

        raise LockOrderViolation, "#{what} requested while holding only an order lock"
      end

      # The order row alone (rank 3), without the event context (rank 2). For
      # work that reads the reservation and records payment bookkeeping but
      # changes no inventory: it then never queues behind the event's
      # checkouts. The block must not complete, fail, cancel or expire the
      # order. Those take the event lock first, and taking it after the order
      # would invert the lock order, so lock_event_context! raises
      # LockOrderViolation inside this block. Nor may it lock or write a row
      # ranked above the order, or insert one that references such a row (an
      # audit naming an organization takes KEY SHARE on it): a waitlist
      # order's cancel holds its organization while it waits for this order.
      # SiteSetting.instance therefore skips fee change activation in here,
      # and FeeChange.activate_due! raises (refuse_inside_order_only_lock!).
      def with_order_only_lock!(order)
        state = ActiveSupport::IsolatedExecutionState
        state[ORDER_ONLY_LOCK_DEPTH] = state[ORDER_ONLY_LOCK_DEPTH].to_i + 1
        Order.transaction do
          order.lock!
          yield
        end
      ensure
        state[ORDER_ONLY_LOCK_DEPTH] -= 1
      end

      # late_completion: the caller confirmed with the provider that this
      # payment succeeded and the hold has only lapsed by time. Fulfil it
      # normally when the inventory is still free; otherwise release it and
      # refund the buyer automatically (LateCaptureRefundJob).
      #
      # The creator and hosted-checkout webhook already hold the event context
      # when passing event_context_locked. Every later lock is still acquired.
      #
      # provider_lookup: { provider_object_id:, livemode: } when the caller
      # retrieved the PaymentIntent over the authenticated API instead of
      # receiving a signed webhook. Together with the exact amount and
      # currency it is the evidence a never-fulfilled classification needs.
      def complete!(order, payment: nil, webhook_event: nil, provider_amount_cents: nil, provider_currency: nil, wallet_type: nil,
        late_completion: false, event_context_locked: false, provider_lookup: nil, fresh_ticket_holds: nil, offline_cash_at: nil,
        suppress_confirmation_email: false)
        if event_context_locked && !Order.connection.transaction_open?
          raise ArgumentError, "event_context_locked requires the caller's open transaction"
        end

        if fresh_ticket_holds && (!event_context_locked || late_completion || webhook_event || provider_lookup)
          raise ArgumentError, "Fresh holds require immediate local checkout completion"
        end

        if offline_cash_at && (!fresh_ticket_holds || order.offline_cash_details.blank? || order.payment_method != "door_cash")
          raise ArgumentError, "Offline cash completion requires a journaled cash sale and fresh holds"
        end

        AuditContext.set(fail_open: true) do
          complete_with_audit!(order, payment: payment, webhook_event: webhook_event,
            provider_amount_cents: provider_amount_cents, provider_currency: provider_currency, wallet_type: wallet_type,
            late_completion: late_completion, event_context_locked: event_context_locked, provider_lookup: provider_lookup,
            fresh_ticket_holds: fresh_ticket_holds, offline_cash_at: offline_cash_at,
            suppress_confirmation_email: suppress_confirmation_email)
        end
      end

      def complete_with_audit!(order, payment: nil, webhook_event: nil, provider_amount_cents: nil, provider_currency: nil, wallet_type: nil,
        late_completion: false, event_context_locked: false, provider_lookup: nil, fresh_ticket_holds: nil, offline_cash_at: nil,
        suppress_confirmation_email: false)
        evidence = capture_evidence(webhook_event, provider_lookup, provider_amount_cents, provider_currency)
        completed_now = false
        completed_late = false

        Passes::Locking.with_lock_retry do
          completed_now = false
          completed_late = false
          Order.transaction do
          lock_event_context!(order) unless event_context_locked
          order.lock! unless fresh_ticket_holds
          payment&.lock! unless fresh_ticket_holds

          if payment && !provider_matches?(payment, provider_amount_cents, provider_currency)
            record_provider_mismatch!(order, payment, webhook_event, provider_amount_cents, provider_currency)
            next
          end

          if order.completed? || order.partially_refunded? || order.refunded?
            record_capture_on_released_or_fulfilled_order!(order, payment, webhook_event, evidence)
            next
          end

          # The legacy guard (no late-capture exception) stays until A3; a
          # classified payment never reopens either.
          reopen_expired = late_completion && webhook_event && order.online_door_card? && order.expired? &&
            payment && !late_capture_recorded?(payment)
          unless order.pending? || reopen_expired
            mark_payment_succeeded!(payment)
            # One late capture, one exception and one refund job: a second
            # notice for the same payment (the expiry job's own check, then
            # the webhook) must not open a duplicate.
            next if payment && late_capture_recorded?(payment)

            issue = ReconciliationException.create!(
              order: order,
              payment: payment,
              webhook_event: webhook_event,
              code: "late_payment_success_after_inventory_release",
              details: { order_status: order.status }
            )
            classify_order_capture!(order, payment, issue, webhook_event, evidence)
            # Enqueued after commit (ApplicationJob.enqueue_after_transaction_commit).
            LateCaptureRefundJob.perform_later(payment.id) if payment
            next
          end

          # Inserted in our transaction. The order and holds cannot be
          # changed by another session, and checkout owns the inventory locks.
          if fresh_ticket_holds
            holds = fresh_ticket_holds
            catalog_holds = []
          else
            holds = order.inventory_holds.order(:id).lock.to_a
            catalog_holds = order.catalog_item_holds.order(:id).lock.to_a
            # docs/LOCKING.md: order holds (3), offer (4), inventory (5).
            claimed_offer = lock_claimed_waitlist_offer!(order)
            # Checkout locks ticket types before the seat session. Match that
            # order so a reused hold cannot deadlock a payment finalization.
            holds.map(&:ticket_type).uniq(&:id).sort_by(&:id).each(&:lock!)
            lock_inventory_allocations!(holds)
            holds.map(&:pricing_tier).compact.uniq(&:id).sort_by(&:id).each(&:lock!)
            seat_session = order.seat_hold_session
          end
          seat_session&.lock!
          seat_hold_invalid = seat_session && (!seat_session.status_claimed? || seat_session.expires_at <= Time.current)
          inventory_valid = if reopen_expired
            catalog_holds.empty? && holds.any? && holds.all? { |hold| hold.expired? && hold.release_reason == "hold_expired" }
          else
            (holds + catalog_holds).all?(&:active?)
          end
          unusable = (holds.empty? && catalog_holds.empty?) || seat_hold_invalid || !inventory_valid
          if !reopen_expired && !holds.empty? && pass_nights_exhausted?(holds)
            release_locked_order!(order, reason: "pass_all_included_nights_cancelled", expired: false,
              claimed_offer: claimed_offer, holds: holds, catalog_holds: catalog_holds)
            if payment.present?
              mark_payment_succeeded!(payment)
              issue = ReconciliationException.create!(
                order: order,
                payment: payment,
                webhook_event: webhook_event,
                code: "pass_all_included_nights_cancelled",
                details: { reason: "All included nights for a pass in this order were cancelled before completion" }
              )
              classify_order_capture!(order, payment, issue, webhook_event, evidence)
              LateCaptureRefundJob.perform_later(payment.id)
            end
            next
          end
          lapsed = reopen_expired || (holds + catalog_holds).any? { |hold| hold.expires_at <= Time.current }
          completed_late = lapsed && !unusable && late_completion && payment.present? &&
            late_capacity_available?(order, holds, catalog_holds, claimed_offer, seat_session)
          admission_ended = order.online_door_card? && door_admission_ended?(order.event, holds)
          if unusable || admission_ended || (lapsed && !completed_late)
            if order.pending?
              release_locked_order!(order, reason: "payment_succeeded_after_hold_expiry", expired: true,
                claimed_offer: claimed_offer, holds: holds, catalog_holds: catalog_holds)
            end
            mark_payment_succeeded!(payment)
            issue = ReconciliationException.create!(
              order: order,
              payment: payment,
              webhook_event: webhook_event,
              code: "late_payment_success_after_hold_expiry",
              details: admission_ended ? { reason: "admission_ended" } : {}
            )
            classify_order_capture!(order, payment, issue, webhook_event, evidence) if payment
            LateCaptureRefundJob.perform_later(payment.id) if payment
            next
          end

          allocation_ids_by_item = {}
          holds.each do |hold|
            if hold.allocation_drawn? && !completed_late
              allocation_ids_by_item[hold.order_item_id] = hold.inventory_allocation_draws.order(:id).flat_map do |draw|
                allocation = draw.inventory_allocation
                unless order.skip_allocation_stock_increment
                  allocation.update!(issued_quantity: allocation.issued_quantity + draw.quantity)
                end
                Array.new(draw.quantity, allocation.id)
              end
            end
            unless order.skip_allocation_stock_increment
              hold.ticket_type.increment!(:quantity_sold, hold.quantity)
              if hold.pricing_tier
                hold.pricing_tier.increment!(:quantity_sold, hold.quantity)
              end
            end
            if reopen_expired
              hold.update!(status: :consumed, consumed_at: Time.current, released_at: nil, release_reason: nil)
            else
              hold.consume!
            end
          end

          catalog_holds.map(&:catalog_item).uniq(&:id).sort_by(&:id).each(&:lock!)
          catalog_holds.each do |hold|
            hold.catalog_item.increment!(:quantity_sold, hold.quantity)
            hold.consume!
          end

          issued_tickets = issue_tickets!(order, fresh_items: fresh_ticket_holds&.map(&:order_item),
            allocation_ids_by_item: allocation_ids_by_item)
          Seating::SessionLifecycle.consume!(seat_session, tickets: issued_tickets) if seat_session
          finalize_promo!(order, late: completed_late)
          finalize_waitlist_offer!(claimed_offer)
          record_promoter_commission!(order)
          mark_payment_succeeded!(payment)
          # The verified payment that fulfilled the order, recorded once so a
          # later distinct capture can be told apart without guessing.
          # Issue guest access in the same completion UPDATE (already under the
          # order lock) so MessageDeliveryJob never locks orders while rendering
          # and the checkout critical section stays within its SQL budget.
          completion_attrs = {
            status: :completed,
            completed_at: offline_cash_at || Time.current,
            expires_at: nil,
            expired_at: nil,
            wallet_type: wallet_type,
            fulfilled_by_payment_id: payment&.id
          }
          if !(offline_cash_at || suppress_confirmation_email || order.roster_order?) &&
              order.user_id.nil? && order.guest_access_revoked_at.nil? && order.guest_access_expires_at.nil?
            completion_attrs[:guest_access_expires_at] = GuestOrderAccess.default_expires_at(order)
          end
          order.update!(completion_attrs)
          # p1.14. Catch up any sale-owned lost dispute that arrived BEFORE
          # this order was fulfilled. `CommissionReversal#ready_to_evaluate_
          # dispute?` skips a dispute whose order has no earned commission or
          # is not yet fulfilled; now that both are true the dispute is safe
          # to apply. This guards against a provider that never redelivers
          # the `charge.dispute.closed` webhook after the order completes.
          catch_up_pre_fulfillment_disputes!(order)
          # A night cancelled while this pass checkout was in flight was issued
          # no ticket; add the order's share to that night's refund run.
          Passes::NightRefunds.cover_missed_nights!(order) if issued_tickets.any?(&:pass_nights_missed)
          PublicEventCache.bump_after_commit! if completed_late
          AuditLogger.record!(action: "order.completed", auditable: order,
            organization: order.event.organization, event: order.event, outcome: "succeeded",
            deduplication_key: "order:#{order.id}:completed",
            after_data: { status: order.status }, metadata: { payment_id: payment&.id, late_completion: completed_late || nil }.compact,
            **(webhook_event ? { source: "provider" } : {}))
          record_marketplace_purchase!(order, new_order: fresh_ticket_holds.present?)
          if order.roster_order?
            Event.where(id: order.event_id).update_all("admission_manifest_generation = admission_manifest_generation + 1")
          end
          unless offline_cash_at || suppress_confirmation_email || order.roster_order?
            EmailService.send_order_confirmation_async(order)
          end
          completed_now = true
          end
        end

        completed_now ? :completed : :unchanged
      end

      private :complete_with_audit!

      def fail!(order, payment: nil, failure_code: nil, failure_message: nil, reason: "payment_failed")
        Passes::Locking.with_lock_retry do
          Order.transaction do
            lock_event_context!(order)
            order.lock!
            payment&.lock!
            payment&.update!(
              status: :failed,
              failed_at: Time.current,
              failure_code: failure_code,
              failure_message: failure_message
            ) unless payment && (payment.succeeded? || payment.partially_refunded? || payment.refunded?)
            if order.pending?
              holds, catalog_holds = lock_order_holds!(order)
              release_locked_order!(order, reason: reason, claimed_offer: lock_claimed_waitlist_offer!(order),
                holds: holds, catalog_holds: catalog_holds)
            end
          end
        end
      end

      def cancel!(order, reason: "buyer_cancelled", closed_checkout_session_id: nil)
        payments_to_cancel = []
        Passes::Locking.with_lock_retry do
          payments_to_cancel = []
          Order.transaction do
            lock_event_context!(order)
            order.lock!
            raise InvalidTransition, "Only pending orders can be cancelled" unless order.pending?

            holds, catalog_holds = lock_order_holds!(order)
            payments_to_cancel = order.payments.pending.where(provider: "stripe").order(:id).lock.to_a
            if reason == "box_office_cancelled" &&
                payments_to_cancel.any? { |payment| payment.stripe_checkout_session_id != closed_checkout_session_id }
              raise InvalidTransition, "The Stripe checkout changed. Reload to cancel it."
            end

            release_locked_order!(order, reason: reason, claimed_offer: lock_claimed_waitlist_offer!(order),
              holds: holds, catalog_holds: catalog_holds)
            cancel_pending_payments!(order, at: Time.current)
          end
        end
        cancel_provider_payments!(order, payments_to_cancel)
      end

      # Returns whether this call expired the order. False also when the
      # provider check failed: the order stays pending for the expiry job.
      def expire!(order, at: Time.current, provider_expired: false)
        begin
          provider_check = expiry_provider_check(order, at: at)
        rescue ProviderCheckUnavailable
          return false
        end
        expired_now, payments_to_cancel = expire_after_provider_check!(order, provider_check, at: at,
          provider_expired: provider_expired)
        cancel_provider_payments!(order, payments_to_cancel)
        expired_now
      end

      # Expiry in three steps, for ExpireInventoryHoldsJob to run the two
      # network steps for several orders at once. expire! is exactly
      # expiry_provider_check, then expire_after_provider_check!, then
      # cancel_expired_provider_payments!.
      #
      # Step 1, network only, no locks. Ask the provider before releasing: a
      # payment that already succeeded (for example, its webhook is delayed)
      # must be fulfilled or refunded, never cancelled underneath the buyer.
      # Returns [payment, intent] for a succeeded payment, otherwise nil.
      # Raises ProviderCheckUnavailable when Stripe could not answer: an
      # unknown status is never treated as unpaid (until
      # PROVIDER_CHECK_DEFER_LIMIT, after which the cancel follow-up rechecks).
      def expiry_provider_check(order, at:)
        return if order.online_door_card?

        succeeded_provider_payment(order, at: at)
      end

      # Step 2, database only (event -> order -> holds -> payments, as before).
      # provider_check is step 1's result for this order. Returns
      # [expired_now, payments_to_cancel]; the caller cancels those at the
      # provider after this commits (step 3).
      def expire_after_provider_check!(order, provider_check, at:, provider_expired: false)
        if provider_check
          payment, intent = provider_check
          complete!(order, payment: payment, provider_amount_cents: intent.amount_received,
            provider_currency: intent.currency, late_completion: true,
            provider_lookup: { provider_object_id: intent.id, livemode: intent.livemode })
          order.reload
          return [order.expired?, []] unless order.pending?
        end
        payments_to_cancel = []
        expired_now = false
        Passes::Locking.with_lock_retry do
          payments_to_cancel = []
          expired_now = false
          Order.transaction do
            lock_event_context!(order)
            order.lock!
            return [false, []] unless order.pending? && order.expires_at.present? && (provider_expired || order.expires_at <= at)

            holds, catalog_holds = lock_order_holds!(order)
            payments_to_cancel = order.payments.pending.where(provider: "stripe").order(:id).lock.to_a
            release_locked_order!(order, reason: "hold_expired", expired: true, at: at,
              claimed_offer: lock_claimed_waitlist_offer!(order), holds: holds, catalog_holds: catalog_holds)
            cancel_pending_payments!(order, at: at)
            expired_now = true
          end
        end
        [expired_now, payments_to_cancel]
      end

      # Step 3, network only (and the payment's own follow-up columns). A
      # failed or interrupted cancel is retried by ProviderCancelFollowUp.
      def cancel_expired_provider_payments!(order, payments)
        cancel_provider_payments!(order, payments, timeout: EXPIRY_PROVIDER_CANCEL_TIMEOUT)
      end

      # A capture an older release acknowledged on a sold order without
      # classifying it (A1-R1 recheck blocker 3), found by
      # NeverFulfilledReconcile from its signed receipt. Applies exactly what
      # this release does when that notice arrives: fulfilling-payment
      # recovery from the completion audit, then payment-scope
      # classification, or the ownership-ambiguous hold. Caller holds
      # organization -> event -> order -> payment.
      def record_discovered_capture!(order, payment, webhook_event, evidence)
        raise ArgumentError, "discovery must run inside the reconcile transaction" unless Order.connection.transaction_open?

        record_capture_on_released_or_fulfilled_order!(order, payment, webhook_event, evidence)
      end

      private

      # Network call; never run while holding the order or event locks.
      def succeeded_provider_payment(order, at:)
        return unless order.pending? && order.expires_at.present? && order.expires_at <= at

        payment = order.payments.pending.where(provider: "stripe").where.not(provider_payment_id: nil).order(:id).last
        return unless payment && %w[test live].include?(payment.provider_environment)

        intent = Timeout.timeout(PROVIDER_CHECK_TIMEOUT) { StripeService.retrieve_payment_intent(payment) }
        return unless intent.status.to_s == "succeeded" && intent.id == payment.provider_payment_id &&
          intent.livemode == (payment.provider_environment == "live")

        [payment, intent]
      rescue Stripe::StripeError, StripeService::PaymentError, IOError, Timeout::Error => e
        # Ticket holds stop counting at expires_at, so deferring blocks no
        # buyer. An assigned seat stays reserved until its hold is released,
        # so a seat order is released now; ProviderCancelFollowUp then cancels
        # its intent, or completes and refunds it if Stripe shows a capture.
        deferred = order.expires_at > at - PROVIDER_CHECK_DEFER_LIMIT && order.seat_hold_session.nil?
        Rails.logger.warn({ event: "order_expiry_payment_check_failed", order_id: order.id, error_class: e.class.name,
          outcome: deferred ? "deferred" : "released_with_follow_up" }.to_json)
        raise ProviderCheckUnavailable, "Payment status unavailable (#{e.class.name})" if deferred

        nil
      end

      # Runs under the completion locks (event, order, holds, ticket types,
      # tiers), which serialize every capacity decision for this event. Only
      # plain ticket orders qualify; seats, waitlist offers and add-ons are
      # released and refunded instead.
      def late_capacity_available?(order, holds, catalog_holds, claimed_offer, seat_session)
        return false if claimed_offer || seat_session || catalog_holds.any? || !order.event.published?
        return false if pass_nights_exhausted?(holds)

        now = Time.current
        types_free = holds.group_by(&:ticket_type).all? do |ticket_type, type_holds|
          available = order.online_door_card? ? ticket_type.door_available_quantity : ticket_type.available_quantity
          available >= type_holds.sum(&:quantity)
        end
        tiers_free = holds.select(&:pricing_tier).group_by(&:pricing_tier).all? do |tier, tier_holds|
          next true unless tier.quantity_based?

          remaining = tier.quantity_limit - tier.quantity_sold - tier.inventory_holds.current.sum(:quantity) -
            tier.waitlist_offers.holding_inventory.sum(:quantity) - tier.active_seat_holds_quantity(now)
          remaining >= tier_holds.sum(&:quantity)
        end
        types_free && tiers_free && event_capacity_free?(order.event, holds, now)
      end

      def lock_inventory_allocations!(holds)
        drawn_ids = holds.select(&:allocation_drawn?).map(&:id)
        return if drawn_ids.empty?

        allocations = InventoryAllocationDraw.where(inventory_hold_id: drawn_ids).select(:inventory_allocation_id)
        InventoryAllocation.where(id: allocations).order(:id).lock("FOR NO KEY UPDATE").load
      end

      def pass_nights_exhausted?(holds)
        holds.map(&:ticket_type).uniq(&:id).any? do |ticket_type|
          ticket_type.pass? && !ticket_type.included_events.where.not(status: Event::INELIGIBLE_PASS_NIGHT_STATUSES).exists?
        end
      end

      def door_admission_ended?(event, holds, at: Time.current)
        return true if event.completed? || event.effective_ends_at <= at

        holds.map(&:ticket_type).uniq(&:id).any? do |type|
          if type.pass?
            !type.included_events.where.not(status: Event::INELIGIBLE_PASS_NIGHT_STATUSES + [:completed])
              .where("COALESCE(events.ends_at, events.starts_at) > ?", at).exists?
          else
            (event.ends_at || event.starts_at) <= at
          end
        end
      end

      def event_capacity_free?(event, holds, now)
        total_quantity = holds.sum(&:quantity)
        if event.max_capacity.present? && EventCapacity.remaining_for(event, at: now) < total_quantity
          return false
        end

        pass_demand = Hash.new(0)
        holds.each do |hold|
          next unless hold.ticket_type.pass?

          hold.ticket_type.included_events.where.not(status: Event::INELIGIBLE_PASS_NIGHT_STATUSES).each do |included_event|
            pass_demand[included_event] += hold.quantity * hold.ticket_type.admissions_per_night
          end
        end
        pass_demand.all? do |included_event, demand|
          included_event.max_capacity.blank? || EventCapacity.remaining_for(included_event, at: now) >= demand
        end
      end

      def lock_event_context!(order)
        refuse_inside_order_only_lock!("Event context")
        if order.waitlist_offer&.claimed?
          order.event.organization.lock!
        elsif order.source == "box_office" && order.inventory_holds.where(allocation_drawn: true).exists?
          # The allocation issuance audit references the organization.
          order.event.organization.lock!("FOR KEY SHARE")
        end
        Passes::Locking.lock_events_for_order!(order)
      end

      def lock_claimed_waitlist_offer!(order)
        offer = order.waitlist_offer
        return unless offer&.claimed?

        WaitlistLocks.with(entry: offer.waitlist_entry, offer: offer) { offer if offer.claimed? }
      end

      def lock_order_holds!(order)
        [order.inventory_holds.active.order(:id).lock.to_a, order.catalog_item_holds.active.order(:id).lock.to_a]
      end

      def provider_matches?(payment, amount_cents, currency)
        amount_matches = amount_cents.nil? || payment.amount_cents == amount_cents.to_i
        currency_matches = currency.nil? || payment.currency.casecmp?(currency.to_s)
        amount_matches && currency_matches
      end

      def record_provider_mismatch!(order, payment, webhook_event, amount_cents, currency)
        code = payment.amount_cents == amount_cents.to_i ? "payment_currency_mismatch" : "payment_amount_mismatch"
        ReconciliationException.create!(
          order: order,
          payment: payment,
          webhook_event: webhook_event,
          code: code,
          expected_amount_cents: payment.amount_cents,
          actual_amount_cents: amount_cents,
          expected_currency: payment.currency,
          actual_currency: currency
        )
      end

      # What proved this capture, for NeverFulfilledClassification. A signed
      # webhook receipt names its own PaymentIntent; an API lookup passes the
      # retrieved intent's ID and mode. Anything else is no evidence.
      def capture_evidence(webhook_event, provider_lookup, amount_cents, currency)
        base = { "amount_cents" => amount_cents, "currency" => currency&.to_s&.downcase }
        if webhook_event
          object = webhook_event.payload.to_h.dig("data", "object").to_h
          base.merge("source" => "signed_webhook", "webhook_event_id" => webhook_event.id,
            "event_type" => webhook_event.event_type, "provider_object_id" => object["id"])
        elsif provider_lookup
          base.merge("source" => "provider_lookup", "provider_object_id" => provider_lookup[:provider_object_id],
            "livemode" => provider_lookup[:livemode])
        end
      end

      def late_capture_recorded?(payment)
        UnfulfilledCapture.exists?(payment_id: payment.id) ||
          ReconciliationException.where(payment: payment, code: LateCaptureRefund::CODES).exists?
      end

      # Order scope: the order was released and no capture on it fulfilled it.
      # Written in the same transaction as the capture and its exception.
      def classify_order_capture!(order, payment, issue, webhook_event, evidence)
        NeverFulfilledClassification.classify!(order: order, payment: payment, code: issue.code,
          provider_evidence: evidence, exception: issue, webhook_event: webhook_event)
      end

      # A success notice for an order that already completed, or that a
      # refund has since moved to partially refunded or refunded.
      #
      # - Never-fulfilled order: a distinct capture is another order-scope
      #   capture (the marker keeps its first time). It opens the ordinary
      #   late-capture exception but enqueues no refund: the order-wide refund
      #   path cannot return a second capture on its own balance, so its
      #   repayment waits for the per-payment workflow (tranche 4).
      # - Fulfilled order: a distinct capture is payment scope, keyed by the
      #   order's verified fulfilling payment. It never touches the sale.
      #   Legacy orders recover that payment only from the completion audit;
      #   without it the capture is quarantined as ambiguous ownership.
      def record_capture_on_released_or_fulfilled_order!(order, payment, webhook_event, evidence)
        return unless payment

        previously_captured = payment.succeeded? || payment.partially_refunded? || payment.refunded?
        mark_payment_succeeded!(payment)
        return unless NeverFulfilledClassification.applicable?(payment)
        return if UnfulfilledCapture.exists?(payment_id: payment.id)

        if order.never_fulfilled?
          return if late_capture_recorded?(payment)

          issue = ReconciliationException.create!(order: order, payment: payment, webhook_event: webhook_event,
            code: "late_payment_success_after_inventory_release",
            details: { order_status: order.status, second_capture: true })
          classify_order_capture!(order, payment, issue, webhook_event, evidence)
          return
        end
        return if payment.id == order.fulfilled_by_payment_id

        fulfilling_id = order.fulfilled_by_payment_id || recover_fulfilling_payment!(order, payment, previously_captured)
        return if fulfilling_id == :not_second_capture || fulfilling_id == payment.id

        if fulfilling_id.nil?
          ReconciliationException.find_by(payment: payment, code: NeverFulfilledClassification::OWNERSHIP_AMBIGUOUS_CODE) ||
            ReconciliationException.create!(order: order, payment: payment, webhook_event: webhook_event,
              code: NeverFulfilledClassification::OWNERSHIP_AMBIGUOUS_CODE,
              details: { reason: "no_completion_evidence", order_status: order.status })
          return
        end

        issue = ReconciliationException.find_by(payment: payment, code: NeverFulfilledClassification::SECOND_CAPTURE_CODE) ||
          ReconciliationException.create!(order: order, payment: payment, webhook_event: webhook_event,
            code: NeverFulfilledClassification::SECOND_CAPTURE_CODE,
            details: { fulfilling_payment_id: fulfilling_id, order_status: order.status })
        NeverFulfilledClassification.classify!(order: order, payment: payment, code: "unfulfilled_second_capture",
          capture_scope: "payment", provider_evidence: evidence, exception: issue, webhook_event: webhook_event)
      end

      # Positive completion provenance only: the order.completed audit's
      # payment_id naming a captured, unclassified payment on this order. The
      # audit is written fail-open, so its absence proves nothing and the
      # earliest capture is never assumed. Returns the fulfilling payment ID,
      # :not_second_capture for a repeated notice of the order's only capture,
      # or nil when ownership is ambiguous.
      def recover_fulfilling_payment!(order, payment, previously_captured)
        audit = AuditLog.where(action: "order.completed", deduplication_key: "order:#{order.id}:completed").order(:id).first
        claimed = audit&.metadata.to_h["payment_id"]
        candidate = order.payments.find_by(id: claimed) if claimed.present?
        if candidate && (candidate.succeeded? || candidate.partially_refunded? || candidate.refunded?) &&
            !UnfulfilledCapture.exists?(payment_id: candidate.id)
          order.update!(fulfilled_by_payment_id: candidate.id)
          AuditLogger.record!(action: "order.fulfilling_payment_recovered", auditable: order,
            organization: order.event.organization, event: order.event, outcome: "succeeded",
            deduplication_key: "order:#{order.id}:fulfilling_payment_recovered",
            metadata: { payment_id: candidate.id, completion_audit_id: audit.id })
          SaleEffectHold.release_later!(order)
          return candidate.id
        end

        others = order.payments.where(status: %i[succeeded partially_refunded refunded]).where.not(id: payment.id).exists?
        return :not_second_capture if candidate.nil? && previously_captured && !others

        nil
      end

      def mark_payment_succeeded!(payment)
        return unless payment

        # Capture success predates any refund. A delayed or duplicate capture
        # notification must not erase the later financial outcome.
        unless payment.partially_refunded? || payment.refunded?
          payment.update!(status: :succeeded, succeeded_at: payment.succeeded_at || Time.current)
        end
        StripeProcessingFees.request!(payment)
      end

      def release_locked_order!(order, reason:, expired: false, at: Time.current, claimed_offer: nil,
        holds:, catalog_holds:)
        holds.select(&:active?).each do |hold|
          hold.release!(reason: reason, expired: expired, at: at)
        end
        catalog_holds.select(&:active?).each do |hold|
          hold.release!(reason: reason, expired: expired, at: at)
        end
        release_waitlist_offer!(claimed_offer, at: at)
        if order.seat_hold_session
          Seating::SessionLifecycle.release!(order.seat_hold_session, reason: reason, expired: expired, at: at,
            allow_claimed: true)
        end
        order.promo_redemption&.update!(status: :released, released_at: at) if order.promo_redemption&.reserved?
        order.tickets.includes(:ticket_type, :pricing_tier, :order_item).where.not(status: :cancelled).each do |ticket|
          ticket.release_inventory! if ticket.order_item_id.nil?
          ticket.update!(status: :cancelled)
        end
        order.update!(
          status: expired ? :expired : :cancelled,
          cancelled_at: expired ? nil : at,
          expired_at: expired ? at : nil,
          expires_at: nil
        )
        if order.online_door_card?
          order.payments.each do |payment|
            if OnlineDoorSale.setup_attempted?(payment) || payment.provider_payment_id.present?
              ExpireDoorCheckoutSessionJob.perform_later(payment.id)
            end
          end
        end
        AuditLogger.record!(action: "order.#{expired ? 'expired' : 'cancelled'}", auditable: order,
          organization: order.event.organization, event: order.event, outcome: "succeeded",
          deduplication_key: "order:#{order.id}:#{order.status}",
          before_data: { status: "pending" }, after_data: { status: order.status },
          metadata: { reason: reason })
      end

      def issue_tickets!(order, fresh_items: nil, allocation_ids_by_item: {})
        issued = []
        (fresh_items || order.order_items.item_ticket).each do |item|
          existing = fresh_items ? [] : order.tickets.where(order_item_id: item.id).order(:id).to_a
          # Attendee details validated at checkout, in ticket order.
          attendees = Array(item.metadata.to_h["attendees"])
          waiver_plans = Array(item.metadata.to_h["waiver_plans"])
          admissions = item.ticket_type.admissions_for_pass
          assigned_holds = fresh_items ? [] : item.seat_holds.status_claimed.includes(:event_seat).order(:event_seat_id).to_a
          if assigned_holds.any?
            if item.ticket_type.pass?
              raise InvalidTransition, "Multi-night pass ticket types cannot be issued with assigned seats"
            end
            unless assigned_holds.length == item.quantity
              raise InvalidTransition, "Assigned seats do not match the order item quantity"
            end
            assigned_holds.each_with_index do |hold, index|
              ticket = existing.find { |candidate| candidate.event_seat_id == hold.event_seat_id }
              ticket ||= order.tickets.create!(
                order_item: item,
                ticket_type: item.ticket_type,
                pricing_tier: item.pricing_tier,
                event: order.event,
                event_seat: hold.event_seat,
                face_value_cents: item.face_value_cents,
                **attendee_attributes(order, attendees[index])
              )
              ticket.issue_qr_code!
              record_ticket_responses!(order, item, ticket, attendees[index])
              record_ticket_waivers!(order, ticket, waiver_plans[index])
              issued << ticket
            end
            next
          end
          allocation_ids = allocation_ids_by_item.fetch(item.id, [])
          if item.ticket_type.pass?
            # Loaded once per line, shared by every pass on it.
            nights = item.ticket_type.ticket_type_included_events.includes(:included_event).map(&:included_event)
            issuance_nights = if !order.correction_pass_child_slots.nil?
              slot_event_ids = order.correction_pass_child_slots.map { |slot| slot[:event_id] }.uniq.sort
              slot_event_ids.empty? ? [] : Event.where(id: slot_event_ids).order(:id).to_a
            else
              nights
            end
            pass_basis, pass_missed = if order.correction_pass_basis.present?
              [order.correction_pass_basis, []]
            else
              Passes::Issuance.basis(order, nights)
            end
            active_correction_slots = order.correction_pass_child_slots&.reject { |slot| slot[:cancelled] }
            waiver_night_ids = if !active_correction_slots.nil?
              active_correction_slots.map { |slot| slot[:event_id] }.uniq
            else
              issuance_nights.select(&:eligible_pass_night?).map(&:id)
            end
            # One query per line: with no published waiver on the pass event or
            # any active issued night, no admission can need a signing link.
            pass_waivers_possible = EventWaiver.published.where(event_id: [order.event_id, *waiver_night_ids]).exists?
          end
          (item.quantity - existing.length).times do
            # Assigned at insert, so issue_qr_code! below needs no second write.
            existing << order.tickets.create!(
              order_item: item,
              ticket_type: item.ticket_type,
              pricing_tier: item.pricing_tier,
              event: order.event,
              qr_code: SecureRandom.uuid,
              inventory_allocation_id: allocation_ids[existing.length],
              pass_night_event_ids: pass_basis.presence,
              face_value_cents: item.face_value_cents,
              **attendee_attributes(order, attendees[existing.length * admissions])
            )
          end
          existing.each { |ticket| ticket.pass_nights_missed = pass_missed } if item.ticket_type.pass?
          existing.each_with_index do |ticket, index|
            ticket.issue_qr_code!
            record_ticket_responses!(order, item, ticket, attendees[index * admissions])
            if ticket.pass_parent?
              pass_attendees = attendees.slice(index * admissions, admissions) || []
              Passes::Issuance.call(
                order: order,
                parent_ticket: ticket,
                included_events: issuance_nights,
                attendees: pass_attendees,
                child_slots: order.correction_pass_child_slots
              )
              admission_numbers = if !active_correction_slots.nil?
                active_correction_slots.map { |slot| slot[:pass_admission_number] }.uniq.sort
              else
                (1..admissions).to_a
              end
              admission_numbers.each do |admission_number|
                record_ticket_waivers!(
                  order,
                  ticket,
                  waiver_plans[index * admissions + (admission_number - 1)],
                  pass_admission_number: admission_number
                )
                next unless pass_waivers_possible

                ensure_pass_waiver_link!(
                  order,
                  ticket,
                  pass_admission_number: admission_number,
                  attendee: pass_attendees[admission_number - 1]
                )
              end
            else
              record_ticket_waivers!(order, ticket, waiver_plans[index])
            end
          end
          issued.concat(existing)
        end
        issued
      end

      def ensure_pass_waiver_link!(order, parent_ticket, pass_admission_number: 1, attendee: nil)
        status = Waivers::TicketStatus.for(
          parent_ticket,
          include_active_link: true,
          pass_admission_number: pass_admission_number
        )
        return unless status.waiver_required? && !status.waiver_signed?
        return if status.active_link.present?

        details = attendee.to_h
        target_email = details["attendee_email"].to_s.strip.downcase.presence ||
          parent_ticket.attendee_email.to_s.strip.downcase.presence ||
          order.buyer_email.to_s.strip.downcase
        return if target_email.blank? || MessageDelivery.placeholder_email?(target_email)

        Waivers::SigningLinks.issue!(
          ticket: parent_ticket,
          pass_admission_number: pass_admission_number,
          recipient_email: target_email,
          participant_name: details["attendee_name"].presence || parent_ticket.attendee_name,
          locale: order.locale,
          send_email: true
        )
      end

      # The buyer stays the ticket holder; only the name (and email, when
      # collected) printed on the ticket and shown at the door change.
      def attendee_attributes(order, attendee)
        details = attendee.to_h
        name = details["attendee_name"].presence
        email = details["attendee_email"].presence
        if order.roster_order? && order.roster_placeholder_email?
          return { attendee_name: name || order.buyer_name, attendee_email: nil, holder_email: nil }
        end
        return {} unless name || email

        { attendee_name: name || order.buyer_name, attendee_email: email || order.buyer_email,
          holder_email: order.buyer_email }
      end

      def record_ticket_waivers!(order, ticket, plan, pass_admission_number: 1)
        waivers = Array(plan.to_h["waivers"])
        return if waivers.empty?

        existing_ids = ticket.waiver_acceptances
          .where(holder_generation: ticket.waiver_generation, pass_admission_number: pass_admission_number)
          .pluck(:event_waiver_id).to_set
        sign_later_entry = nil
        waivers.each do |entry|
          if entry["mode"] == "sign_later"
            sign_later_entry ||= entry
            next
          end
          waiver_id = entry["event_waiver_id"].to_i
          next if waiver_id <= 0 || existing_ids.include?(waiver_id)

          accepted_at = begin
            Time.zone.parse(entry["accepted_at"].to_s)
          rescue ArgumentError, TypeError
            nil
          end || Time.current

          order.waiver_acceptances.create!(
            ticket: ticket,
            event_waiver_id: waiver_id,
            holder_generation: ticket.waiver_generation,
            pass_admission_number: pass_admission_number,
            version: entry["version"],
            content_digest: entry["content_digest"],
            participant_name: entry["participant_name"],
            signed_name: entry["signed_name"],
            is_minor: entry["is_minor"] == true,
            minor_age: entry["minor_age"],
            minor_date_of_birth: entry["minor_date_of_birth"],
            guardian_name: entry["guardian_name"],
            guardian_signed_name: entry["guardian_signed_name"],
            guardian_relationship: entry["guardian_relationship"],
            ip_address: entry["ip_address"],
            user_agent: entry["user_agent"],
            signing_method: "checkout",
            accepted_at: accepted_at
          )
          existing_ids << waiver_id
        end

        return unless sign_later_entry

        target_email = sign_later_entry["participant_email"].to_s.strip.downcase.presence ||
          ticket.attendee_email.to_s.strip.downcase.presence ||
          order.buyer_email.to_s.strip.downcase
        return if target_email.blank? || MessageDelivery.placeholder_email?(target_email)

        Waivers::SigningLinks.issue!(
          ticket: ticket,
          pass_admission_number: pass_admission_number,
          recipient_email: target_email,
          participant_name: sign_later_entry["participant_name"],
          locale: order.locale,
          send_email: true
        )
      end

      # Idempotent: a retried issuance never duplicates a ticket's answers.
      # Questions are key-share locked so they cannot be deleted mid-issuance;
      # RegistrationQuestion refuses deletion while a pending order holds
      # answers. If one is missing anyway (removed outside the app), tickets
      # still issue, the accepted snapshot stays on the order item, and the
      # gap is reported for follow-up.
      def record_ticket_responses!(order, item, ticket, attendee)
        answers = Array(attendee.to_h["answers"])
        return if answers.empty?

        answered = ticket.registration_responses.pluck(:registration_question_id).to_set
        questions = order.event.registration_questions.where(id: answers.map { |answer| answer["question_id"] })
          .order(:id).lock("FOR KEY SHARE").index_by(&:id)
        answers.each do |answer|
          question = questions[answer["question_id"]]
          if question.nil?
            report_missing_question!(order, item, answer)
            next
          end
          next if answered.include?(question.id)

          ticket.registration_responses.create!(
            order: order,
            registration_question: question,
            prompt_snapshot: answer["prompt"],
            kind_snapshot: RegistrationQuestion.kinds.fetch(answer["kind"]),
            required_snapshot: answer["required"] == true,
            options_snapshot: Array(answer["options"]),
            answer: { "value" => answer["value"] },
            answered_at: item.created_at
          )
        end
      end

      def report_missing_question!(order, item, answer)
        message = "Registration question #{answer['question_id']} was deleted before order #{order.id} was paid; " \
          "its answer remains on order item #{item.id}"
        Rails.logger.warn("[OrderLifecycle] #{message}")
        Sentry.capture_message(message, level: :warning)
      end

      def finalize_waitlist_offer!(offer)
        return unless offer&.claimed?

        offer.update!(status: :converted, converted_at: Time.current, token_version: offer.token_version + 1)
        offer.waitlist_entry.update!(status: :converted, expires_at: nil)
      end

      def release_waitlist_offer!(offer, at: Time.current)
        return unless offer&.claimed?

        offer.update!(status: :expired, token_version: offer.token_version + 1)
        offer.waitlist_entry.update!(status: :waiting, expires_at: nil, notified_at: nil)
      end

      def record_promoter_commission!(order)
        attribution = order.referral_attribution
        return unless attribution

        # Donations are excluded from promoter commission; tickets and merch/extras still earn it.
        commissionable_cents = order.order_items.where.not(item_kind: OrderItem.item_kinds[:donation]).sum(:organizer_proceeds_cents)
        # p1.14: earn at the locked snapshot with exact integer half-up
        # arithmetic, matching `CommissionReversal`. A legacy attribution
        # with a NULL snapshot keeps the old "current rate" behaviour.
        bps = attribution.commission_bps_snapshot || attribution.promoter.commission_bps
        amount = ((commissionable_cents.to_i * bps.to_i) + 5_000) / 10_000
        return unless amount.positive?

        PromoterCommissionEntry.find_or_create_by!(idempotency_key: "commission:order:#{order.id}") do |entry|
          entry.promoter = attribution.promoter
          entry.order = order
          entry.kind = :earned
          entry.amount_cents = amount
          entry.currency = order.currency
          entry.occurred_at = Time.current
        end
      end

      # p1.14. Called inside the completion transaction after the order is
      # marked fulfilled and `fulfilled_by_payment_id` is bound. Any lost
      # sale-owned dispute whose closed webhook arrived pre-fulfillment was
      # skipped by `CommissionReversal#ready_to_evaluate_dispute?`; reapply
      # each one here so the kind-3 deduction is booked even if the provider
      # never redelivers the webhook. Mirrors `RefundCreator`'s excess
      # handling so the `commission_over_reversed` finance exception reflects
      # the post-catch-up live state.
      def catch_up_pre_fulfillment_disputes!(order)
        return unless order.referral_attribution

        lost_disputes = order.disputes.lost.on_sale.owned_by_sale
          .where(loss_reversed_at: nil)
          .where.not(payment_id: nil)
        return if lost_disputes.empty?

        lost_disputes.find_each do |dispute|
          result = Commerce::CommissionReversal.call(order: order, source: dispute)
          next if result.replayed? || !result.applied?

          if result.excess?
            Commerce::CommissionReversalException.record_excess!(order, result, source: dispute)
          else
            Commerce::CommissionReversalException.resolve_if_excess_cleared!(order, source: dispute)
          end
        end
      end

      def record_marketplace_purchase!(order, new_order: false)
        attribution = order.acquisition_attribution
        return unless attribution

        attributes = {
          event: order.event, distribution_link_id: attribution.distribution_link_id,
          event_referral_id: attribution.event_referral_id, visitor_hash: attribution.visitor_hash,
          source: attribution.source, medium: attribution.medium, campaign: attribution.campaign, occurred_at: Time.current
        }
        if new_order
          MarketplaceFunnelEvent.create!(order: order, stage: :purchase, **attributes)
        else
          MarketplaceFunnelEvent.find_or_create_by!(order: order, stage: :purchase) do |funnel_event|
            funnel_event.assign_attributes(attributes)
          end
        end
      end

      # A late completion's hold lapsed, so another buyer may have taken the
      # code's last use meanwhile, and an expired order's redemption was
      # already released. The buyer paid the discounted price: complete anyway,
      # count the use again (toward max_uses and max_per_buyer), and leave an
      # audit note when that went over either cap rather than refund a paid
      # order over a code count.
      def finalize_promo!(order, late: false)
        redemption = order.promo_redemption
        return unless redemption&.reserved? || (late && redemption&.released?)

        promo = redemption.promo_code
        # docs/LOCKING.md rank 6: after the order's inventory rows.
        promo.lock!
        record_over_redemption!(order, promo, redemption) if late
        promo.increment!(:current_uses, redemption.units)
        redemption.update!(status: :finalized, finalized_at: Time.current, released_at: nil)
      end

      def record_over_redemption!(order, promo, redemption)
        others = promo.promo_redemptions.where.not(id: redemption.id)
        if promo.max_uses
          used = others.finalized.sum(:units) + others.reserved.joins(:order)
            .where(orders: { status: Order.statuses[:pending] }).where("orders.expires_at > ?", Time.current).sum(:units)
          exceeded = :max_uses if used + redemption.units > promo.max_uses
        end
        if !exceeded && promo.max_per_buyer
          # A released redemption is not capacity-consuming, but a still-reserved
          # one (completed late before the expiry job ran) is, so take it out to
          # leave only the buyer's other uses.
          buyer_used = promo.buyer_units(email: order.buyer_email, user: order.user)
          buyer_used -= redemption.units if redemption.reserved?
          exceeded = :max_per_buyer if buyer_used + redemption.units > promo.max_per_buyer
        end
        return unless exceeded

        AuditLogger.record!(action: "promo_code.over_redeemed", auditable: promo,
          organization: order.event.organization, event: order.event, outcome: "succeeded",
          deduplication_key: "promo_code:#{promo.id}:over_redeemed:order:#{order.id}",
          metadata: { order_id: order.id, cap: exceeded.to_s, max_uses: promo.max_uses, max_per_buyer: promo.max_per_buyer,
            uses_before: exceeded == :max_uses ? used : buyer_used, units: redemption.units,
            note: "Payment finished after the hold expired; the buyer paid the discounted price, so the order was completed" }.compact)
      end

      # Marks the order's pending payments cancelled in one statement. Each
      # Stripe intent HåfaPass will cancel after commit is stamped due for the
      # cancel follow-up, so a cancel that fails, or never runs because the
      # process stopped after this commit, is retried
      # (ProviderCancelFollowUp). A successful cancel clears the stamp.
      def cancel_pending_payments!(order, at:)
        follow_up = order.online_door_card? ? nil : at + ProviderCancelFollowUp::FIRST_RETRY_AFTER
        order.payments.pending.update_all([
          "status = :cancelled, stripe_checkout_url = NULL, updated_at = :at, " \
            "provider_cancel_due_at = CASE WHEN :follow_up IS NOT NULL AND #{ProviderCancelFollowUp::ELIGIBLE_SQL} " \
            "THEN CAST(:follow_up AS timestamp) ELSE provider_cancel_due_at END",
          { cancelled: Payment.statuses[:cancelled], at: at, follow_up: follow_up }
        ])
      end

      def cancel_provider_payments!(order, payments, timeout: PROVIDER_CANCEL_TIMEOUT)
        payments.each do |payment|
          next if payment.provider_payment_id.blank? || order.online_door_card?

          Timeout.timeout(timeout) do
            StripeService.cancel_payment_intent(
              payment.provider_payment_id,
              idempotency_key: "cancel:payment:#{payment.id}",
              payment: payment
            )
          end
          ProviderCancelFollowUp.settled!(payment) if ProviderCancelFollowUp.eligible?(payment)
        rescue Stripe::StripeError, StripeService::PaymentError, IOError, Timeout::Error => e
          ProviderCancelFollowUp.failed!(payment, e, attempt: 0)
        end
      end
    end
  end
end

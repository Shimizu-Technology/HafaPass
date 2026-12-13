# frozen_string_literal: true

require "timeout"

module Commerce
  class OrderCreator
    HOLD_DURATION = 10.minutes
    ONLINE_DOOR_HOLD_DURATION = 35.minutes
    SETUP_LEASE_DURATION = 1.minute
    PROVIDER_REQUEST_TIMEOUT = 30.seconds

    PAID_SALES_OPEN_SOON = "Paid ticket sales open soon"
    PROMO_CODE_REQUIRED = "Re-enter your promo code and try again"
    # Stripe's smallest USD card charge. A promo that leaves 1–49¢ cannot be paid.
    MINIMUM_CHARGE_CENTS = 50
    MINIMUM_CHARGE_MESSAGE = "Card payments must be at least $0.50. Remove the promo code or add tickets."
    MINIMUM_CATALOG_CHARGE_MESSAGE = "Card payments must be at least $0.50. Enter $0.50 or more to continue."
    ACTIVE_CHECKOUT_EXISTS = "You already have a checkout in progress for this event. Finish or cancel it, " \
      "or try again in 10 minutes."
    NETWORK_HOLD_LIMIT = "Too many tickets are being held from your network right now. Try again in a few minutes."
    NETWORK_FREE_LIMIT = "Your network has reached the free ticket limit for this event. " \
      "Contact the organizer if you need more tickets."
    # Guam carrier NAT and venue Wi-Fi put many buyers behind one address, so
    # the per-network caps start loose (held) or off (free) and log every
    # denial for tuning. See docs/OPERATIONS_RUNBOOK.md.
    DEFAULT_MAX_HELD_TICKETS_PER_IP = 60
    DEFAULT_MAX_FREE_TICKETS_PER_IP = 0
    FREE_TICKET_WINDOW = 1.hour
    CAP_ALERT_INTERVAL = 10.minutes
    @cap_alerts = {}
    @cap_alert_mutex = Mutex.new
    class CheckoutError < StandardError
      attr_accessor :terminal_failure
      attr_reader :code

      def initialize(message = nil, code: nil, retryable: false)
        @code = code
        @retryable = retryable
        super(message)
      end

      def retryable?
        @retryable
      end
    end
    class TransientCheckoutError < CheckoutError
      def initialize(message = nil, code: nil)
        super(message, code: code, retryable: true)
      end
    end
    class AttendeeGroupingChanged < CheckoutError; end
    class AgeConfirmationRefreshRequired < CheckoutError; end
    EXEMPT_AGE_SOURCES = %w[box_office guest_list comp organizer_comp roster_import roster_manual sponsor_comp].freeze
    SPONSOR_COMP_SOURCE = "sponsor_comp"
    SPONSOR_CLAIM_SOURCE = "sponsor_claim"
    SPONSOR_PACKAGE_SOURCES = [SPONSOR_COMP_SOURCE, SPONSOR_CLAIM_SOURCE].freeze

    class PricingConflict < CheckoutError
      attr_reader :details

      def initialize(message, at:, **details)
        super(message)
        @details = { server_now: at.utc.iso8601(3) }.merge(details)
      end
    end
    class PriceChanged < PricingConflict; end
    class StockUnavailable < CheckoutError; end
    class SalesClosed < PricingConflict; end
    class RefreshRequired < PriceChanged; end
    LEGACY_REFRESH_WINDOW_DAYS = Integer(ENV.fetch("FEE_CHANGE_LEGACY_REFRESH_DAYS", "7"))

    Result = Data.define(:order, :payment, :payment_intent, :guest_access_token)

    def self.call(**)
      new(**).call
    end

    def self.cap_alert_due?(key, now: Time.current)
      @cap_alert_mutex.synchronize do
        last = @cap_alerts[key]
        next false if last && last > now - CAP_ALERT_INTERVAL

        @cap_alerts.delete_if { |_entry, at| at <= now - CAP_ALERT_INTERVAL } if @cap_alerts.size > 500
        @cap_alerts[key] = now
        true
      end
    end

    def self.reset_cap_alerts!
      @cap_alert_mutex.synchronize { @cap_alerts.clear }
    end

    def initialize(event:, line_items:, buyer_email:, buyer_name:, buyer_phone: nil, marketing_opt_in: false, platform_opt_in_at: nil, user: nil, sold_by: nil, promo_code_id: nil, promo_code: nil,
      payment_required: nil, service_fee: true, complimentary: false, source: nil, payment_method: nil,
      payment_provider: nil, buyer_terms_version: nil, buyer_terms_digest: nil, buyer_terms_accepted_at: nil,
      catalog_items: nil, registration_answers: nil, attendee_assignments: nil, require_registration_answers: false,
      waiver_acceptances: nil, expected_required_waiver_ids: nil, age_acknowledgement: nil, referral_code: nil, attribution: nil, waitlist_offer_token: nil, seat_hold_token: nil, live_money_proof_authorization: nil,
      waiting_room_token: nil, cash_sale_key: nil, cash_sale_request_digest: nil, checkout_key_digest: nil, checkout_request_digest: nil,
      checkout_attempt: nil, checkout_lease_token: nil, expected_total_cents: nil, client_quote_required: false,
      checkout_ip_digest: nil, enforce_buyer_limits: false, cash_sale_context_locked: false, roster_issuance_context_locked: false,
      locale: AppLocale::DEFAULT, sales_location: nil, sponsor_comp_context: nil,
      inventory_allocation_id: nil, guest_list_entry: nil, guest_list_actor: nil, request_ip: nil, request_user_agent: nil)
      @event = event
      @line_items = line_items
      @buyer_email = buyer_email
      @buyer_name = buyer_name
      @buyer_phone = buyer_phone
      @marketing_opt_in = marketing_opt_in
      @platform_opt_in_at = platform_opt_in_at
      @user = user
      @sold_by = sold_by
      @promo_code_id = promo_code_id
      # The code the buyer typed is the only selector. A promo ID never picks a
      # code on its own, so guessing another code's ID cannot apply its discount.
      @promo_code_input = promo_code
      @payment_required = payment_required
      @service_fee = service_fee
      @complimentary = complimentary
      @source = source
      @payment_method = payment_method
      @payment_provider = payment_provider
      @buyer_terms_version = buyer_terms_version
      @buyer_terms_digest = buyer_terms_digest
      @buyer_terms_accepted_at = buyer_terms_accepted_at
      @catalog_items = catalog_items || []
      @registration_answers = registration_answers || {}
      # Per-ticket attendee names, emails and ticket-scoped answers, each
      # { ticket_type_id, index, attendee_name, attendee_email, registration_answers }.
      @attendee_assignments = attendee_assignments || []
      # Buyer checkout must supply every required answer and attendee detail.
      # Trusted staff sales (box office cash and card, guest list) may omit
      # them; any answer staff do supply is still validated.
      @require_registration_answers = require_registration_answers
      @waiver_acceptances = waiver_acceptances || []
      @expected_required_waiver_ids = expected_required_waiver_ids
      @age_acknowledgement = age_acknowledgement
      @normalized_age_acknowledgement = nil
      @request_ip = request_ip
      @request_user_agent = request_user_agent
      @referral_code = referral_code
      @attribution = attribution || {}
      @waitlist_offer_token = waitlist_offer_token
      @waiting_room_token = waiting_room_token
      @seat_hold_token = seat_hold_token
      @live_money_proof_authorization = live_money_proof_authorization
      @checkout_key_digest = checkout_key_digest
      @checkout_request_digest = checkout_request_digest
      @checkout_attempt = checkout_attempt
      @checkout_lease_token = checkout_lease_token
      @expected_total_cents = expected_total_cents
      @client_quote_required = client_quote_required
      # Public buyer checkout only (one live checkout per buyer, per-network
      # caps, blank max_per_order = 10): staff, guest-list and cash sales are trusted.
      @checkout_ip_digest = checkout_ip_digest
      @enforce_buyer_limits = enforce_buyer_limits
      @cash_sale_key = cash_sale_key
      @cash_sale_request_digest = cash_sale_request_digest
      @cash_sale_context_locked = cash_sale_context_locked
      @roster_issuance_context_locked = roster_issuance_context_locked
      @sales_location = sales_location
      @inventory_allocation_id = inventory_allocation_id
      @guest_list_entry = guest_list_entry
      @guest_list_actor = guest_list_actor
      roster_comp = Order::ROSTER_SOURCES.include?(source.to_s) && complimentary && !enforce_buyer_limits
      guest_comp = source == "guest_list" && complimentary && !enforce_buyer_limits
      if (@inventory_allocation_id || @guest_list_entry) && !(guest_comp || (roster_comp && @guest_list_entry.nil?))
        raise ArgumentError, "Only staff complimentary orders may specify an inventory hold or guest entry"
      end
      @sponsor_comp_context = sponsor_comp_context
      validate_sponsor_comp_arguments!
      # The buyer's language for receipts and ticket emails; staff-created orders stay English.
      @locale = AppLocale.normalize(locale) || AppLocale::DEFAULT
    end

    def call
      if @enforce_buyer_limits && !@checkout_attempt
        CheckoutWaitingRooms::Admission.preflight!(event: event, token: @waiting_room_token,
          key_digest: @checkout_key_digest, request_digest: @checkout_request_digest, seat_hold_token: seat_hold_token, user: user,
          line_items: line_items, catalog_items: catalog_items)
      end
      if @checkout_key_digest && !@checkout_attempt
        claim = CheckoutAttempt.claim!(key_digest: @checkout_key_digest, request_digest: @checkout_request_digest)
        @checkout_attempt = claim.attempt
        @checkout_lease_token = claim.lease_token
      end
      order = nil
      payment = nil
      # Late arrivals after a sell-out are refused here, without queueing for
      # the event lock that every successful checkout needs.
      reject_exhausted_ticket_types!
      prepare_registration_input unless @checkout_attempt&.order_id
      prepare_age_acknowledgement_input unless @checkout_attempt&.order_id
      @code_unlock_ids = prefetch_code_unlocks
      # Activate any due scheduled fee change before acquiring checkout locks so
      # age disclosure approval, fee calculation, and checkout totals read the
      # same SiteSetting state without running fee activation under locks.
      # Sponsor comp issuance activates it before taking its package prefix.
      SiteSetting.instance unless @cash_sale_context_locked || @sponsor_comp_context || @checkout_attempt&.order_id

      Passes::Locking.with_lock_retry do
        order = nil
        payment = nil
        @inventory_exhausted = false
        @sales_snapshot = nil
        @locked_events_by_id = nil
        @sponsor_package_context_locked = false
        @roster_reserved_by_ticket_type_id = {}
        Order.transaction do
        lock_checkout_context!
        if (previous = @checkout_attempt&.order)
          unless previous.checkout_key_digest == @checkout_key_digest && previous.event_id == event.id && previous.checkout_request_digest == @checkout_request_digest &&
              previous.checkout_recovery_expires_at&.future?
            raise CheckoutError, "Checkout recovery does not match this request or has expired"
          end
          order = previous
          payment = previous.payments.order(:id).last
          next
        end
        admission = if @enforce_buyer_limits && CheckoutWaitingRooms::Admission.required?(event)
          CheckoutLock.with_timeout do
            CheckoutWaitingRooms::Admission.check!(event: event, token: @waiting_room_token, consume: true,
              attempt: @checkout_attempt, seat_hold_token: seat_hold_token, user: user,
              line_items: line_items, catalog_items: catalog_items)
          end
        end
        validate_launch_scope!
        at = Time.current.utc
        unless (@sponsor_comp_context&.correction? && !event.cancelled_or_archived_from_cancelled?) || sales_open_under_lock?(at)
          if event.sales_blocker(at: at) == :pass_nights_cancelled
            raise CheckoutError, "All included nights for this pass have been cancelled"
          end

          raise SalesClosed.new("This event is not currently on sale", at: at)
        end
        lock_guest_list_entry! unless @sponsor_package_context_locked
        offer = claimable_waitlist_offer!
        # Kept for the code check: a staff-issued offer may name a hidden type.
        @claimed_offer = offer
        selections, at = locked_selections!(offer: offer)
        age_evidence = resolve_age_acknowledgement!(selections, at: at)
        if selections.any?
          requested_quantity = selections.sum { |selection| selection[:quantity] }
          LivePilot.enforce_inventory_cap!(
            event: event,
            requested_quantity: requested_quantity,
            same_slot_credit: @sponsor_comp_context&.correction? ? requested_quantity : 0
          )
        end
        validate_seating_selection!(selections) if selections.any? || seat_hold_token.present?
        catalog_selections = locked_catalog_selections!
        enforce_event_capacity!(selections, offer: offer, at: at)
        validate_registration!(selections)
        promoter = locked_promoter
        settings = SiteSetting.read_only_instance
        totals = calculate_totals(selections, catalog_selections, settings: settings)
        # Public catalog-only orders must meet the $0.50 minimum even when
        # payment is simulated or items are $0, preventing zero-dollar email
        # spam and free-stock drain without waiting-room or ticket caps.
        if @enforce_buyer_limits && selections.empty? && totals[:total_cents] < MINIMUM_CHARGE_CENTS
          raise CheckoutError, MINIMUM_CATALOG_CHARGE_MESSAGE
        end
        # Only buyer checkout can come from a stale cached page; server-side
        # callers such as guest list redemption never send a displayed total.
        if @client_quote_required && @expected_total_cents.blank? && FeeChange.where.not(activated_at: nil)
            .where("activated_at >= ?", LEGACY_REFRESH_WINDOW_DAYS.days.ago).exists?
          raise RefreshRequired.new("Prices were updated — please refresh the page to see the current total.", at: at,
            **pricing_quote(selections, totals))
        end
        if @expected_total_cents.present? && @expected_total_cents.to_s != totals[:total_cents].to_s
          raise PriceChanged.new("Ticket price changed. Review the updated total before paying.", at: at,
            **pricing_quote(selections, totals))
        end
        # Free orders never contact a payment provider and must remain usable
        # even when paid checkout is unavailable.
        requires_payment = totals[:total_cents].positive? &&
          (payment_required.nil? ? StripeService.payment_enabled?(settings: settings) : payment_required)
        validate_online_door_checkout!(totals, selections) if online_door_card?
        validate_production_payment!(totals, requires_payment, settings: settings)
        # Stripe's minimum only; cash and card-present terminals have none.
        if requires_payment && stripe_payment? && totals[:total_cents] < MINIMUM_CHARGE_CENTS
          raise CheckoutError, selections.empty? ? MINIMUM_CATALOG_CHARGE_MESSAGE : MINIMUM_CHARGE_MESSAGE
        end
        validate_live_money_proof_scope!(totals)
        enforce_buyer_checkout_limits!(selections, totals) if @enforce_buyer_limits
        expires_at = if online_door_card?
          ONLINE_DOOR_HOLD_DURATION.from_now.change(usec: 0)
        else
          requires_payment && totals[:total_cents].positive? ? HOLD_DURATION.from_now : 1.minute.from_now
        end

        # Availability adds the buyer's offer back, so leave it in the
        # reservation totals until all availability checks have passed.
        offer&.update!(status: :claimed, claimed_at: at)
        order = Order.create!(
          user: user,
          sold_by: @sold_by,
          event: event,
          promo_code: totals[:promo_code],
          status: :pending,
          currency: "usd",
          subtotal_cents: totals[:subtotal_cents],
          service_fee_cents: totals[:service_fee_cents],
          discount_cents: totals[:discount_cents],
          total_cents: totals[:total_cents],
          buyer_email: buyer_email,
          buyer_name: buyer_name,
          buyer_phone: buyer_phone,
          marketing_opt_in: @marketing_opt_in,
          platform_opt_in_at: @platform_opt_in_at,
          locale: @locale,
          source: source,
          payment_method: payment_method,
          sales_location: @sales_location,
          checkout_key_digest: @sponsor_comp_context&.order_key_digest || @checkout_key_digest,
          checkout_request_digest: @sponsor_comp_context&.request_digest || @checkout_request_digest,
          checkout_recovery_expires_at: @checkout_key_digest ? 30.minutes.from_now : nil,
          checkout_ip_digest: @checkout_ip_digest,
          cash_sale_key: @cash_sale_key,
          cash_sale_request_digest: @cash_sale_request_digest,
          buyer_terms_version: buyer_terms_version,
          buyer_terms_digest: buyer_terms_digest,
          buyer_terms_accepted_at: buyer_terms_accepted_at,
          fee_policy_snapshot: event.fee_policy,
          buyer_fee_percent_snapshot: event.buyer_fee_percent,
          processing_fee_bearer_snapshot: totals[:processing_fee_bearer],
          organizer_fee_cents: totals[:organizer_fee_cents],
          age_acknowledgement_status: age_evidence[:status],
          age_acknowledged_at: age_evidence[:acknowledged_at],
          age_acknowledgement_scope: age_evidence[:scope],
          expires_at: expires_at
        )

        if @sponsor_comp_context&.correction?
          order.skip_allocation_stock_increment = true
          order.correction_pass_basis = @sponsor_comp_context.correction_pass_basis
          order.correction_pass_child_slots = @sponsor_comp_context.correction_pass_child_slots
        end

        if event.live_money_proof_candidate?
          LiveMoneyProofAuthorizations::Manager.claim!(
            authorization: live_money_proof_authorization, order: order, amount_cents: totals[:total_cents],
            user: user, buyer_email: buyer_email
          )
        end

        admission&.update!(order: order, consumed_at: Time.current)
        ticket_holds = create_ledger!(order, selections, catalog_selections, totals, expires_at)
        claim_seat_hold!(order)
        reserve_promo!(order, totals, expires_at)
        record_registration!(order)
        record_referral!(order, promoter)
        record_acquisition!(order)
        offer&.update!(order: order)

        fresh_holds = ticket_holds if catalog_selections.empty? && offer.nil? && seat_hold_token.blank?
        if requires_payment && order.total_cents.positive?
          provider = payment_provider.presence || "stripe"
          # Read once so the environment and its platform account always agree.
          payment_mode = settings.payment_mode if provider == "stripe"
          payment = order.payments.create!(
            provider: provider,
            provider_environment: payment_mode,
            provider_platform_account_id: payment_mode ? StripeService.platform_account_id(payment_mode) : nil,
            idempotency_key: "#{provider}:payment:order:#{order.id}",
            amount_cents: order.total_cents,
            currency: order.currency,
            status: :pending
          )
        elsif order.total_cents.positive? && payment_method.present?
          payment = order.payments.create!(
            provider: payment_method,
            provider_payment_id: "#{payment_method}_order_#{order.id}",
            idempotency_key: "#{payment_method}:order:#{order.id}",
            amount_cents: order.total_cents,
            currency: order.currency,
            provider_payload: { simulated: !Rails.env.production? },
            status: :pending
          )
          OrderLifecycle.complete!(
            order,
            payment: payment,
            provider_amount_cents: payment.amount_cents,
            provider_currency: payment.currency,
            event_context_locked: true,
            fresh_ticket_holds: fresh_holds
          )
        elsif order.total_cents.positive? && !Rails.env.production? && settings.simulate_mode?
          payment = order.payments.create!(
            provider: "stripe",
            provider_environment: "simulate",
            provider_payment_id: "sim_pi_#{SecureRandom.hex(12)}",
            provider_payload: { simulated: true },
            idempotency_key: "simulation:payment:order:#{order.id}",
            amount_cents: order.total_cents,
            currency: order.currency,
            status: :pending
          )
          OrderLifecycle.complete!(order, payment: payment, provider_amount_cents: payment.amount_cents,
            provider_currency: payment.currency, event_context_locked: true, fresh_ticket_holds: fresh_holds)
        else
          OrderLifecycle.complete!(
            order,
            event_context_locked: true,
            fresh_ticket_holds: fresh_holds,
            suppress_confirmation_email: Order::ROSTER_SOURCES.include?(source.to_s)
          )
        end
        @guest_list_entry&.redeem!(order)
        @checkout_attempt&.reserve!(order)
        end
      end
      # After commit, so a public page rebuilt for the new generation already
      # sees the committed sale.
      PublicEventCache.bump_after_commit! if @inventory_exhausted

      intent = unless order.online_door_card?
        if payment&.provider == "stripe" && payment.provider_payment_id.present? && order.pending?
          PaymentRecovery.call(order: order).payment_intent
        else
          create_provider_payment!(order, payment)
        end
      end
      order.reload
      # A sponsor comp is still inside the issuer's transaction. Its recipient
      # access is created by completion and mailed only after the outer commit.
      if order.user_id.nil? && !order.online_door_card? && !order.roster_order? && !@sponsor_comp_context
        guest_access_token = GuestOrderAccess.issue!(order)
      end
      Result.new(order: order, payment: payment&.reload, payment_intent: intent, guest_access_token: guest_access_token)
    rescue CheckoutLock::Busy
      @checkout_attempt&.release!(@checkout_lease_token)
      raise
    rescue StripeService::PaymentError => e
      raise CheckoutError, e.message
    rescue ActiveRecord::RecordInvalid => e
      raise CheckoutError, e.record.errors.full_messages.to_sentence
    end

    private

    attr_reader :event, :line_items, :buyer_email, :buyer_name, :buyer_phone, :user, :promo_code_id,
      :payment_required, :service_fee, :complimentary, :source, :payment_method, :payment_provider
    attr_reader :buyer_terms_version, :buyer_terms_digest, :buyer_terms_accepted_at
    attr_reader :catalog_items, :registration_answers, :waiver_acceptances, :referral_code, :attribution,
      :waitlist_offer_token, :seat_hold_token, :live_money_proof_authorization

    def lock_checkout_context!
      if @sponsor_comp_context
        # docs/LOCKING.md: the issuer already owns attempt → organization →
        # events → ticket types → allocations → package → tiers. Nothing here
        # takes a second attempt or reacquires those rows.
        raise ArgumentError, "Sponsor comp context requires the issuer's open transaction" unless @sponsor_comp_context.current?

        @locked_events_by_id = @sponsor_comp_context.events_by_id
        @sponsor_package_context_locked = true
        return
      end

      if @cash_sale_context_locked
        unless source == "box_office" && payment_method == "door_cash" && Order.connection.transaction_open?
          raise ArgumentError, "Cash sale context requires the caller's open transaction"
        end

        return
      end

      if @roster_issuance_context_locked
        unless Order::ROSTER_SOURCES.include?(source.to_s) && complimentary && !@enforce_buyer_limits && Order.connection.transaction_open?
          raise ArgumentError, "Roster issuance context requires the caller's open transaction"
        end

        return
      end

      if online_door_card?
        # Staff card sales may share this organization with a payout writer.
        # Preserve the org wait, then bound contention on scarce inventory.
        return if CheckoutLock.with_timeout { lock_checkout_attempt! }

        lock_checkout_organization!
        CheckoutLock.with_timeout { lock_checkout_events! }
      elsif @enforce_buyer_limits || source == "box_office"
        CheckoutLock.with_timeout { acquire_checkout_locks! }
      else
        acquire_checkout_locks!
      end
    end

    def acquire_checkout_locks!
      return if lock_checkout_attempt!

      lock_checkout_organization!
      lock_checkout_events!
    end

    def lock_checkout_attempt!
      return false unless @checkout_attempt

      @checkout_attempt.lock!
      unless @checkout_attempt.checkout_key_digest == @checkout_key_digest && @checkout_attempt.request_digest == @checkout_request_digest
        raise CheckoutAttempt::Conflict, "Checkout recovery does not match this request"
      end
      return true if @checkout_attempt.order_id

      @checkout_attempt.verify_owner!(@checkout_lease_token)
      false
    end

    def lock_checkout_organization!
      # Organization rank precedes event locks, matching EventLifecycle#call.
      # Offer claims lock FOR UPDATE; other checkouts take FOR KEY SHARE, which
      # audit_logs inserts require and which stays compatible with FOR NO KEY UPDATE.
      organization_lock = if waitlist_offer_token.present?
        "FOR UPDATE"
      elsif online_door_card?
        "FOR NO KEY UPDATE"
      else
        "FOR KEY SHARE"
      end
      event.organization.lock!(organization_lock)
    end

    def lock_checkout_events!
      # Serialize capacity decisions across this event and any pass-included
      # night events in ascending event.id order (FOR NO KEY UPDATE).
      locked = lock_linked_guest_redemption! ||
        Passes::Locking.lock_events_for_line_items!(event: event, line_items: line_items)
      @locked_events_by_id = locked.index_by(&:id)
      locked
    end

    def prepare_age_acknowledgement_input
      @normalized_age_acknowledgement = AgeRestrictions::Acknowledgement.normalize(@age_acknowledgement)
    rescue AgeRestrictions::Acknowledgement::InvalidError => e
      raise CheckoutError, e.message
    end

    # A sponsor comp is reachable only through the trusted context, and the
    # context only through its source. No request flag selects either.
    def validate_sponsor_comp_arguments!
      if @sponsor_comp_context.nil?
        raise ArgumentError, "Sponsor comp orders require the trusted package context" if SPONSOR_PACKAGE_SOURCES.include?(source.to_s)

        return
      end
      unless @sponsor_comp_context.is_a?(Sponsors::CompContext) && SPONSOR_PACKAGE_SOURCES.include?(source.to_s) && complimentary &&
          !service_fee && payment_required == false && referral_code.blank? && attribution.blank? &&
          !@enforce_buyer_limits && @sponsor_comp_context.locked_event?(event) && @inventory_allocation_id.nil? &&
          @guest_list_entry.nil? && @checkout_key_digest.nil? && @checkout_attempt.nil? && !@cash_sale_context_locked &&
          !@roster_issuance_context_locked && waitlist_offer_token.blank? && seat_hold_token.blank? &&
          catalog_items.empty? && promo_code_id.nil? && @promo_code_input.nil?
        raise ArgumentError, "Sponsor comp context accepts only a trusted complimentary package order"
      end
    end

    def age_acknowledgement_exempt?
      return false if source == "sponsor_claim"
      return true if EXEMPT_AGE_SOURCES.include?(source)
      return true if complimentary

      false
    end

    def resolve_age_acknowledgement!(selections, at:)
      snapshot_types_by_id = @sales_snapshot&.ticket_types&.index_by(&:id) || {}
      resolved_types = selections.map do |selection|
        ticket_type = selection[:ticket_type]
        ticket_type.pass? ? (snapshot_types_by_id[ticket_type.id] || ticket_type) : ticket_type
      end
      current_scope = AgeRestrictions::Resolver.resolve_scope(
        event: event,
        ticket_types: resolved_types,
        events_by_id: @locked_events_by_id || { event.id => event }
      )
      exempt = age_acknowledgement_exempt?
      submitted_scope = @normalized_age_acknowledgement&.fetch("scope")
      if !exempt && submitted_scope && submitted_scope != AgeRestrictions::Resolver.comparable_scope(current_scope)
        raise AgeConfirmationRefreshRequired, AgeRestrictions::Resolver::REFRESH_REQUIRED_MESSAGE
      end

      return { status: nil, acknowledged_at: nil, scope: [] } if current_scope.empty?
      return { status: "exempt", acknowledged_at: nil, scope: current_scope } if exempt
      return { status: "acknowledged", acknowledged_at: at, scope: current_scope } if submitted_scope

      if AgeRestrictions::Resolver.enforcement_enabled?
        raise AgeConfirmationRefreshRequired, AgeRestrictions::Resolver::REFRESH_REQUIRED_MESSAGE
      end

      { status: "not_collected", acknowledged_at: nil, scope: current_scope }
    end

    def validate_launch_scope!
      unless LaunchCapabilities.enabled?(:assigned_seating)
        selected_ids = normalized_quantities.keys
        seated = selected_ids.any? && event.event_seating_configuration&.event_seats&.where(ticket_type_id: selected_ids)&.exists?
        if seat_hold_token.present? || seated
          raise CheckoutError, "Assigned seating is not available in this release"
        end
      end
      unless LaunchCapabilities.enabled?(:advanced_sales_tools)
        if catalog_items.present?
          raise CheckoutError, "Event extras and donations are not available in this release"
        end
      end
    end

    def stripe_payment?
      payment_provider.blank? || payment_provider == "stripe"
    end

    # Public buyer checkout only, before any lock. When a requested ticket
    # type has nothing left in the committed data, refuse with the message the
    # locked selection gives ("Only 0 tickets available for ..."), so buyers
    # arriving after a sell-out do not queue for the event lock. Refusing never
    # oversells, and the locked check taken at the same instant would refuse too.
    #
    # It only answers when the locked path would give this same answer. It
    # falls through whenever the locked path could still sell or reports
    # something else first: a waitlist offer or seat hold brings its own
    # reserved inventory; a checkout key that already has an order is a
    # recovery that returns that order; an unknown ticket type, a launch-scope
    # refusal, a closed event (ended, unpublished, paused, held, unverified
    # organizer, every pass night cancelled: SalesClosed or the pass-night
    # message) and, in ticket type order, a type that is off sale or a pass
    # with no eligible nights each keep their own error. Staff sales (box
    # office, guest list) keep the full path.
    def reject_exhausted_ticket_types!
      return unless @enforce_buyer_limits
      return if waitlist_offer_token.present? || seat_hold_token.present?
      return unless event.published?
      return unless line_items.is_a?(Array) && line_items.any?

      ids = begin
        normalized_quantities.keys
      rescue CheckoutError
        return # The full path reports invalid line items in its usual order.
      end
      at = Time.current
      # One committed snapshot (the shape sales_open_under_lock? loads) answers
      # the event, ticket type and pass-night checks in memory.
      snapshot = Event.where(id: event.id)
        .preload(:organizer_profile, ticket_types: { ticket_type_included_events: :included_event }).first
      return unless snapshot

      by_id = snapshot.ticket_types.index_by(&:id)
      ticket_types = ids.sort.map { |id| by_id[id] }
      return if ticket_types.any?(&:nil?)
      # A hidden type reports "not found" or its code's answer from the locked path.
      return if ticket_types.any?(&:hidden?)

      exhausted = ticket_types.each do |ticket_type|
        return unless ticket_type.on_sale?(at: at)
        if ticket_type.pass? && ticket_type.ticket_type_included_events.none? { |link| link.included_event&.eligible_pass_night? }
          return
        end
        break ticket_type if ticket_type_exhausted?(ticket_type)
      end
      return unless exhausted.is_a?(TicketType)
      return unless snapshot.sales_open?(at: at)
      return if @checkout_attempt&.order_id
      return if @checkout_key_digest && Order.exists?(checkout_key_digest: @checkout_key_digest)
      # The locked path owns the selection-wide refusal, even if another
      # selected type also happens to be sold out.
      return if PublicPassAvailability.blocked_type_ids(event: snapshot, ticket_types: ticket_types,
        allow_live_money_proof: authorized_proof_checkout?).any?
      begin
        validate_launch_scope!
      rescue CheckoutError
        return
      end

      raise StockUnavailable, "Only 0 tickets available for #{exhausted.name}"
    end

    def ticket_type_exhausted?(ticket_type)
      ticket_type.quantity_sold >= ticket_type.quantity_available || ticket_type.available_quantity.zero?
    end

    # Both sales checks in a checkout run while this transaction holds the
    # event (and every included night) lock. Ticket type and pass night edits
    # take the same event locks first (Organizer::TicketTypesController), so one
    # snapshot loaded after the locks equals re-reading them, in a handful of
    # queries instead of a dozen per check for a multi-night pass.
    def sales_open_under_lock?(at)
      unless @sales_snapshot
        ticket_types = event.ticket_types.load
        ActiveRecord::Associations::Preloader.new(records: ticket_types.select(&:pass?),
          associations: { ticket_type_included_events: :included_event }).call
        @sales_snapshot = event
      end
      return @sales_snapshot.sales_open?(at: at) unless Order::ROSTER_SOURCES.include?(source.to_s)

      end_anchor = RosterImports::Config.event_end_anchor(@sales_snapshot)
      @sales_snapshot.published? &&
        !@sales_snapshot.sales_suspended? &&
        @sales_snapshot.policy_hold_at.nil? &&
        !@sales_snapshot.no_eligible_pass_nights? &&
        end_anchor.present? &&
        end_anchor > at &&
        @sales_snapshot.organizer_sales_verified?
    end

    # A blank limit means 10 for public checkout. Staff sales (box office,
    # guest list, cash) keep a blank limit as unlimited.
    def max_per_order_for(ticket_type)
      ticket_type.max_per_order || (@enforce_buyer_limits ? TicketType::DEFAULT_MAX_PER_ORDER : nil)
    end

    def online_door_card?
      source == "box_office" && Order::ONLINE_DOOR_CARD_METHODS.include?(payment_method)
    end

    def validate_online_door_checkout!(totals, selections)
      unless event.reload.online_door_card_enabled? && @sold_by &&
          OrganizationAuthorization.allowed?(user: @sold_by, organization: event.organization, permission: :box_office, event: event)
        raise CheckoutError, "Online door card sales are unavailable for this event."
      end
      if totals[:total_cents].zero? || !payment_required || !stripe_payment?
        raise CheckoutError, "Use cash to finish a zero-dollar order."
      end
      line_count = selections.size + (totals[:service_fee_cents].positive? ? 1 : 0)
      raise CheckoutError, "This cart has too many ticket lines for Stripe Checkout." if line_count > 100

      if event.live_money_proof_candidate? || (Rails.env.production? && !PolicyRegistry.production_approved?(read_only: true))
        raise CheckoutError, "Online door card sales are unavailable for this event."
      end
    end

    def validate_production_payment!(totals, requires_payment, settings:)
      return unless Rails.env.production? && totals[:total_cents].positive?
      return if !requires_payment && source == "box_office" && payment_method == "door_cash"

      unless requires_payment
        raise CheckoutError, "A recorded payment is required for paid tickets"
      end
      stripe = stripe_payment?
      if stripe && settings.simulate_mode?
        raise CheckoutError, "Paid tickets are not on sale yet: HåfaPass has not turned on payments"
      end
      # Production test mode is a QA tool: only platform admins buy paid
      # tickets with test cards, so no one else holds a test-paid ticket that
      # a door would admit. Free tickets stay open to everyone.
      payment_actor = online_door_card? ? @sold_by : user
      raise CheckoutError, PAID_SALES_OPEN_SOON if stripe && settings.test_mode? && !payment_actor&.admin?
      unless event.organization.payout_ready?
        raise CheckoutError, "Paid tickets are not on sale until the organizer adds payout details"
      end
    end

    def validate_live_money_proof_scope!(totals)
      unless event.live_money_proof_candidate?
        raise CheckoutError, "A live-money proof authorization cannot be used for a normal event" if
          live_money_proof_authorization
        return
      end
      unless live_money_proof_authorization&.event_id == event.id
        raise CheckoutError, "An approved live-money proof authorization is required"
      end
      unless user&.admin? && promo_code_id.blank? && @promo_code_input.blank? && catalog_items.empty? && referral_code.blank? &&
          waitlist_offer_token.blank? && seat_hold_token.blank? && totals[:total_cents].between?(1, live_money_proof_authorization.max_amount_cents)
        raise CheckoutError, "The live-money proof order exceeds its approved buyer, item, or amount scope"
      end
    end

    def validate_seating_selection!(selections)
      configuration = event.event_seating_configuration
      return unless configuration&.status_active?

      seated_ticket_type_ids = configuration.event_seats.distinct.pluck(:ticket_type_id)
      selects_reserved_inventory = selections.any? { |selection| seated_ticket_type_ids.include?(selection[:ticket_type].id) }
      if selects_reserved_inventory && seat_hold_token.blank?
        raise CheckoutError, "Select and reserve seats before checkout"
      end
      if seat_hold_token.present? && !selects_reserved_inventory
        raise CheckoutError, "The seat hold does not match this ticket order"
      end
    end

    def claim_seat_hold!(order)
      return if seat_hold_token.blank?

      Seating::SessionLifecycle.claim!(
        token: seat_hold_token,
        event: event,
        order: order,
        order_items: order.order_items.item_ticket.to_a
      )
    rescue Seating::SessionLifecycle::SessionError => e
      raise CheckoutError, e.message
    end

    def normalized_quantities
      return @normalized_quantities if @normalized_quantities

      if line_items.nil? || (line_items.is_a?(Array) && line_items.empty?)
        if catalog_items.is_a?(Array) && catalog_items.any?
          return @normalized_quantities = {}
        end

        raise CheckoutError, "line_items is required and must be a non-empty array"
      end
      raise CheckoutError, "line_items is required and must be a non-empty array" unless line_items.is_a?(Array)

      @normalized_quantities = line_items.each_with_object(Hash.new(0)) do |item, quantities|
        ticket_type_id = item[:ticket_type_id] || item["ticket_type_id"]
        quantity = (item[:quantity] || item["quantity"]).to_i
        raise CheckoutError, "Quantity must be greater than 0" unless quantity.positive?

        quantities[ticket_type_id.to_i] += quantity
      end
    end

    def lock_linked_guest_redemption!
      return unless @guest_list_entry&.inventory_allocation_id

      hold = InventoryAllocation.find(@guest_list_entry.inventory_allocation_id)
      return unless hold.sponsor_package_id

      expected = guest_entry_snapshot
      package = SponsorPackage.find(hold.sponsor_package_id)
      if package.organization_id != event.organization_id || waitlist_offer_token.present? || seat_hold_token.present? ||
          catalog_items.present? || normalized_quantities != { @guest_list_entry.ticket_type_id => @guest_list_entry.quantity }
        raise CheckoutError, "Only this guest's reserved quantity can be redeemed from the sponsor package."
      end

      events = Sponsors::PackageManager.new(package, actor: @guest_list_actor).lock_redemption!(hold, @guest_list_entry) do
        validate_locked_guest_entry!(expected)
      end
      event.reload
      @sponsor_package_context_locked = true
      events
    rescue ActiveRecord::RecordNotFound
      raise CheckoutError, "The guest list entry or its hold no longer exists."
    rescue Sponsors::PackageManager::Invalid => error
      raise CheckoutError, error.message
    end

    def guest_entry_snapshot
      @guest_list_entry.attributes.slice("ticket_type_id", "inventory_allocation_id", "quantity", "guest_name", "guest_email", "guest_phone")
    end

    def lock_guest_list_entry!
      return unless @guest_list_entry

      expected = guest_entry_snapshot
      @guest_list_entry.lock!
      validate_locked_guest_entry!(expected)
    end

    def validate_locked_guest_entry!(expected)
      raise CheckoutError, "Already redeemed" if @guest_list_entry.redeemed?
      if @guest_list_entry.event_id != event.id || expected != guest_entry_snapshot
        raise CheckoutError, "The guest list entry changed. Refresh and try again."
      end

      @inventory_allocation_id = @guest_list_entry.inventory_allocation_id
    end

    def locked_allocations(ticket_type_ids, at:)
      # The sponsor comp context already holds its package allocations.
      return {} if @sponsor_comp_context

      scope = InventoryAllocation.where(ticket_type_id: ticket_type_ids)
      if source == "box_office" && seat_hold_token.blank?
        scope = scope.box_office.for_location(@sales_location || event.resolve_box_office_location(nil))
      elsif @inventory_allocation_id
        scope = scope.where(id: @inventory_allocation_id)
      else
        return {}
      end
      scope.select("inventory_allocations.*", Arel.sql(InventoryAllocation::UNASSIGNED_SELECT_SQL, at: at))
        .order(:id).lock("FOR NO KEY UPDATE").group_by(&:ticket_type_id)
    end

    # design-p1.md: the trusted sponsor flow may issue hidden and
    # not-yet-on-sale types (staff already see hidden ones). A switched-off,
    # paused or ended type stays closed to comps as it is to sales.
    def sponsor_comp_issuable?(ticket_type, at)
      !ticket_type.switched_off? && !ticket_type.sales_paused? &&
        (ticket_type.sales_end_at.nil? || ticket_type.sales_end_at > at)
    end

    # Draws the whole line from the package hold already locked by the issuer.
    # The hold's unassigned stock already counts toward event and pass-night
    # capacity, so the issue converts that commitment into tickets.
    def sponsor_comp_draws(ticket_type, quantity, at:)
      allocation = @sponsor_comp_context.allocation_for(ticket_type)
      raise CheckoutError, "Select a hold linked to this sponsor package." unless allocation

      # An earlier recipient's completion in this transaction advanced the
      # issued counter through another instance of this already locked row.
      allocation.reload
      unless @sponsor_comp_context.correction?
        if allocation.remaining_quantity(at: at) < quantity
          raise StockUnavailable, "There are not enough unassigned tickets in #{allocation.name}."
        end
      end

      { allocation => quantity }
    end

    def allocation_draws_for(allocations, quantity)
      if @inventory_allocation_id
        allocation = allocations.find { |row| row.id == @inventory_allocation_id.to_i }
        if allocation&.sponsor_package_id && !@sponsor_package_context_locked
          if @guest_list_entry
            raise Passes::Locking::LockSetChanged, "Sponsor hold linked before guest redemption"
          end

          raise CheckoutError, InventoryAllocation::LINKED_WRITE_ERROR
        end
        roster_source = Order::ROSTER_SOURCES.include?(source.to_s)
        if allocation&.roster_reserved? && !roster_source
          raise CheckoutError, "This hold is reserved for participant roster issuance."
        end
        if roster_source && (!allocation&.roster_reserved? || allocation.unassigned_quantity < quantity)
          raise StockUnavailable, "There are not enough tickets remaining in this roster hold."
        end
        unless allocation && (@guest_list_entry || allocation.unassigned_quantity >= quantity)
          raise CheckoutError, "There are not enough tickets remaining in this hold."
        end

        return { allocation => quantity }
      end

      remaining = quantity
      allocations.sort_by { |allocation| [allocation.sales_location.nil? ? 1 : 0, allocation.id] }.each_with_object({}) do |allocation, draws|
        break draws if remaining.zero?

        draw = [remaining, allocation.unassigned_quantity].min
        next unless draw.positive?

        draws[allocation] = draw
        remaining -= draw
      end
    end

    def locked_selections!(offer: nil)
      if offer && seat_hold_token.present?
        raise CheckoutError, "Waitlist offers cannot be combined with an assigned-seat hold"
      end
      enforce_offer_selection!(offer) if offer
      quantities = normalized_quantities.sort
      if quantities.empty?
        if @guest_list_entry.present? || offer.present? || seat_hold_token.present?
          raise CheckoutError, "line_items is required and must be a non-empty array"
        end

        at = Time.current.utc
        unless sales_open_under_lock?(at)
          raise SalesClosed.new("This event is not currently on sale", at: at)
        end
        return [[], at]
      end
      # docs/LOCKING.md: acquire every ticket type before any tier or seat
      # session, including checkouts with several ticket types.
      roster_source = Order::ROSTER_SOURCES.include?(source.to_s)
      ticket_types = quantities.to_h do |ticket_type_id, _quantity|
        ticket_type = if @sponsor_comp_context
          candidate = @sponsor_comp_context.ticket_type(ticket_type_id)
          candidate if candidate&.event_id == event.id
        else
          event.ticket_types.lock.find_by(id: ticket_type_id)
        end
        unless ticket_type && buyer_may_see?(ticket_type, offer)
          raise CheckoutError, @code_refusal || "Ticket type #{ticket_type_id} not found for this event"
        end
        if roster_reserved_ticket_type?(ticket_type) && !roster_source
          raise CheckoutError, "Ticket type #{ticket_type.name} is reserved for participant roster issuance"
        end
        if roster_source && !roster_reserved_ticket_type?(ticket_type)
          raise CheckoutError, "Roster issuance must target the event's reserved participant roster ticket type"
        end

        [ticket_type_id, ticket_type]
      end
      provisional_session = Seating::Credential.find_session(seat_hold_token) if seat_hold_token.present?
      provisional_holds = provisional_session&.seat_holds&.status_active&.includes(:pricing_tier)&.to_a || []
      at = Time.current.utc
      unless @sponsor_comp_context&.correction? || sales_open_under_lock?(at)
        raise SalesClosed.new("This event is not currently on sale", at: at)
      end
      if offer && !offer.active?(at: at)
        raise CheckoutError, "This waitlist offer is invalid or expired"
      end
      recheck_code_unlocks!(ticket_types, offer, at)
      ensure_public_passes_available!(ticket_types)
      allocations = locked_allocations(ticket_types.keys, at: at)
      tiers = quantities.to_h do |ticket_type_id, _quantity|
        ticket_type = ticket_types.fetch(ticket_type_id)
        seat_hold = provisional_holds.find { |hold| hold.event_seat.ticket_type_id == ticket_type_id }
        tier = if offer
          offer.pricing_tier
        elsif complimentary
          nil
        elsif seat_hold
          seat_hold.pricing_tier
        else
          ticket_type.active_pricing_tier(at: at)
        end
        [ticket_type_id, tier]
      end
      tiers.values.compact.uniq(&:id).sort_by(&:id).each(&:lock!)
      seat_hold_session_for_checkout if seat_hold_token.present?
      sponsor_comp = !@sponsor_comp_context.nil?

      selections = quantities.map do |ticket_type_id, quantity|
        ticket_type = ticket_types.fetch(ticket_type_id)
        # Checked first: cancelling a night also pauses the pass's sales.
        if ticket_type.pass? && !ticket_type.included_events.where.not(status: Event::INELIGIBLE_PASS_NIGHT_STATUSES).exists?
          raise CheckoutError, "All included nights for this pass have been cancelled"
        end
        unless (sponsor_comp && @sponsor_comp_context.correction?) || (sponsor_comp ? sponsor_comp_issuable?(ticket_type, at) : ticket_type.on_sale?(at: at))
          raise SalesClosed.new("#{ticket_type.name} is not currently on sale", at: at)
        end
        seat_holds = seat_hold_selection(ticket_type.id)
        if seat_holds.map(&:id).sort != provisional_holds.select { |hold| hold.event_seat.ticket_type_id == ticket_type_id }.map(&:id).sort ||
            (!complimentary && seat_holds.any? && seat_holds.first.pricing_tier_id != tiers[ticket_type_id]&.id)
          raise CheckoutError, "Your seat hold changed; retry checkout"
        end
        reserved_seat_quantity = seat_holds.length
        allocation_draws = if sponsor_comp
          sponsor_comp_draws(ticket_type, quantity, at: at)
        else
          allocation_draws_for(allocations.fetch(ticket_type.id, []), quantity)
        end
        if roster_source && (@inventory_allocation_id.blank? || allocation_draws.values.sum != quantity)
          raise StockUnavailable, "Roster issuance must draw exclusively from its reserved inventory hold"
        end
        available = if roster_source || sponsor_comp
          allocation_draws.values.sum
        else
          ticket_type.checkout_available_quantity(at: at) + reserved_seat_quantity + allocation_draws.values.sum +
            (offer&.ticket_type_id == ticket_type.id ? offer.quantity : 0)
        end
        if quantity > available
          raise StockUnavailable, "Only #{available} tickets available for #{ticket_type.name}"
        end
        # A sponsor draw converts stock the hold already removed from sale.
        @inventory_exhausted = true if quantity == available && !sponsor_comp
        max_per_order = max_per_order_for(ticket_type)
        if max_per_order && quantity > max_per_order
          raise CheckoutError, "Maximum #{max_per_order} tickets per order for #{ticket_type.name}"
        end
        enforce_door_allocation!(ticket_type, quantity) if source == "box_office" && ticket_type.door_allocation
        enforce_buyer_limit!(ticket_type, quantity)

        tier = tiers[ticket_type_id]
        if tier&.quantity_based?
          enforce_pricing_tier_capacity!(tier, quantity, offer: offer, reserved_seat_quantity: reserved_seat_quantity)
        end
        selection = {
          ticket_type: ticket_type,
          pricing_tier: tier,
          allocation_draws: allocation_draws,
          unit_price_cents: complimentary ? 0 : (seat_holds.first&.unit_price_cents || tier&.price_cents || ticket_type.price_cents),
          quantity: quantity
        }
        selection[:face_value_cents] = @sponsor_comp_context.face_value_cents(ticket_type) if sponsor_comp
        if offer
          selection[:pricing_tier] = offer.pricing_tier
          selection[:unit_price_cents] = offer.unit_price_cents
        end
        selection
      end
      [selections, at]
    end

    def ensure_public_passes_available!(ticket_types)
      return unless @enforce_buyer_limits

      selected_passes = @sales_snapshot.ticket_types.select { |type| type.pass? && ticket_types.key?(type.id) }
      if PublicPassAvailability.blocked_type_ids(event: event, ticket_types: selected_passes,
          events_by_id: @locked_events_by_id, allow_live_money_proof: authorized_proof_checkout?).any?
        raise PublicPassAvailability::Unavailable, PublicPassAvailability::MESSAGE
      end
    end

    def authorized_proof_checkout?
      event.live_money_proof_candidate? && user&.admin? && live_money_proof_authorization&.event_id == event.id
    end

    def pricing_quote(selections, totals)
      {
        current_total_cents: totals[:total_cents],
        subtotal_cents: totals[:subtotal_cents],
        service_fee_cents: totals[:service_fee_cents],
        discount_cents: totals[:discount_cents],
        items: selections.map do |selection|
          ticket_type = selection.fetch(:ticket_type)
          unit_price = selection.fetch(:unit_price_cents)
          {
            ticket_type_id: ticket_type.id,
            name: ticket_type.name,
            active_tier_name: selection[:pricing_tier]&.name,
            unit_price_cents: unit_price,
            all_in_price_cents: unit_price + selection.fetch(:fee_quote).buyer_fee_cents
          }
        end
      }
    end

    def seat_hold_selection(ticket_type_id)
      return [] if seat_hold_token.blank?

      session = seat_hold_session_for_checkout
      holds = session.seat_holds.status_active.joins(:event_seat)
        .where(event_seats: { ticket_type_id: ticket_type_id }).includes(:pricing_tier).order(:event_seat_id).lock.to_a
      if holds.map { |hold| [hold.pricing_tier_id, hold.unit_price_cents] }.uniq.length > 1
        raise CheckoutError, "Selected seats in one price category must share the same active price"
      end
      holds
    end

    def seat_hold_session_for_checkout
      return @seat_hold_session_for_checkout if defined?(@seat_hold_session_for_checkout)

      session = Seating::Credential.find_session(seat_hold_token)
      session&.lock!
      unless session&.status_active? && session.expires_at > Time.current &&
          session.event_seating_configuration.event_id == event.id
        raise CheckoutError, "Your seat hold is invalid or expired"
      end
      @seat_hold_session_for_checkout = session
    end

    def enforce_offer_selection!(offer)
      quantities = normalized_quantities
      unless quantities == { offer.ticket_type_id => offer.quantity }
        raise CheckoutError, "This waitlist offer must be claimed for exactly #{offer.quantity} #{offer.ticket_type.name} tickets"
      end
    end

    def claimable_waitlist_offer!
      return if waitlist_offer_token.blank?

      offer = WaitlistCredential.find_offer(waitlist_offer_token)
      raise CheckoutError, "This waitlist offer is invalid or expired" unless offer

      WaitlistLocks.with(entry: offer.waitlist_entry, offer: offer) do
        unless offer.active? && offer.event_id == event.id &&
            offer.waitlist_entry.email.casecmp?(buyer_email.to_s.strip)
          raise CheckoutError, "This waitlist offer is invalid or expired"
        end
      end

      offer
    end

    def normalized_catalog_quantities
      raise CheckoutError, "catalog_items must be an array" unless catalog_items.is_a?(Array)

      catalog_items.each_with_object({}) do |item, selections|
        catalog_item_id = item[:catalog_item_id] || item["catalog_item_id"]
        quantity = (item[:quantity] || item["quantity"]).to_i
        amount_cents = item[:amount_cents] || item["amount_cents"]
        raise CheckoutError, "Catalog item and quantity are required" if catalog_item_id.blank? || !quantity.positive?
        raise CheckoutError, "A catalog item can only appear once" if selections.key?(catalog_item_id.to_i)

        selections[catalog_item_id.to_i] = { quantity: quantity, amount_cents: amount_cents }
      end
    end

    def locked_catalog_selections!
      normalized_catalog_quantities.sort.map do |catalog_item_id, requested|
        item = event.catalog_items.lock.find_by(id: catalog_item_id)
        raise CheckoutError, "Catalog item #{catalog_item_id} is not available" unless item&.active?
        available = item.available_quantity
        if requested[:quantity] > available
          raise CheckoutError, "Only #{available} remain for #{item.name}"
        end
        @inventory_exhausted = true if item.inventory_quantity.present? && requested[:quantity] == available

        unit_price = item.price_for(requested[:amount_cents])
        { catalog_item: item, quantity: requested[:quantity], unit_price_cents: unit_price }
      rescue ArgumentError => e
        raise CheckoutError, e.message
      end
    end

    def enforce_door_allocation!(ticket_type, requested_quantity)
      remaining = ticket_type.door_cap_remaining
      return if requested_quantity <= remaining

      raise StockUnavailable, "Only #{remaining} door tickets remain for #{ticket_type.name}"
    end

    def enforce_buyer_limit!(ticket_type, requested_quantity)
      return if ticket_type.max_per_buyer.blank?

      normalized_email = buyer_email.to_s.strip.downcase
      completed_quantity = Ticket.joins(:order)
        .where(ticket_type: ticket_type, parent_ticket_id: nil, status: [:issued, :checked_in])
        .where("LOWER(orders.buyer_email) = ?", normalized_email)
        .count
      held_quantity = InventoryHold.joins(:order).current
        .where(ticket_type: ticket_type)
        .where("LOWER(orders.buyer_email) = ?", normalized_email)
        .sum(:quantity)
      remaining = [ticket_type.max_per_buyer - completed_quantity - held_quantity, 0].max
      return if requested_quantity <= remaining

      raise CheckoutError, "Purchase limit is #{ticket_type.max_per_buyer} tickets per buyer for #{ticket_type.name}"
    end

    # Runs under the event lock taken above, so concurrent checkouts for one
    # event cannot both pass. Same-key recovery returns before reaching here.
    def enforce_buyer_checkout_limits!(selections, totals)
      live = event.orders.pending.where("orders.expires_at > ?", Time.current)
      same_buyer = live.where("LOWER(BTRIM(orders.buyer_email)) = ?", buyer_email.to_s.strip.downcase)
      same_buyer = if user
        live.where(user_id: user.id)
      else
        same_buyer.where(checkout_ip_digest: @checkout_ip_digest)
      end
      raise CheckoutError, ACTIVE_CHECKOUT_EXISTS if same_buyer.exists?
      return if @checkout_ip_digest.blank?

      requested = selections.sum { |selection| selection[:quantity] }
      return if requested.zero?
      held_cap = per_ip_cap("HAFAPASS_MAX_HELD_TICKETS_PER_IP", DEFAULT_MAX_HELD_TICKETS_PER_IP)
      if held_cap
        # Live holds only: an expired or released hold no longer counts.
        held = InventoryHold.current.joins(:order)
          .where(event_id: event.id, orders: { checkout_ip_digest: @checkout_ip_digest }).sum(:quantity)
        if held + requested > held_cap
          report_cap_denial!("held_tickets_per_ip", cap: held_cap, counted: held, requested: requested)
          raise CheckoutError, NETWORK_HOLD_LIMIT
        end
      end
      free_cap = per_ip_cap("HAFAPASS_MAX_FREE_TICKETS_PER_IP", DEFAULT_MAX_FREE_TICKETS_PER_IP)
      return unless free_cap && totals[:total_cents].zero?

      issued = Ticket.joins(:order).where(event_id: event.id, parent_ticket_id: nil, status: [:issued, :checked_in])
        .where("tickets.created_at > ?", FREE_TICKET_WINDOW.ago)
        .where(orders: { checkout_ip_digest: @checkout_ip_digest, total_cents: 0 }).count
      return unless issued + requested > free_cap

      report_cap_denial!("free_tickets_per_ip", cap: free_cap, counted: issued, requested: requested)
      raise CheckoutError, NETWORK_FREE_LIMIT
    end

    # A positive integer sets the cap; 0 turns it off. Anything else keeps the default.
    def per_ip_cap(name, default)
      value = Integer(ENV.fetch(name, default.to_s), exception: false)
      value = default if value.nil? || value.negative?

      value.positive? ? value : nil
    end

    # Every denial is logged; Sentry hears about each cap and event at most
    # once per CAP_ALERT_INTERVAL per process, so a busy venue cannot flood it.
    def report_cap_denial!(cap_name, cap:, counted:, requested:)
      details = { event: "checkout_network_cap_denied", cap: cap_name, limit: cap, counted: counted,
        requested: requested, event_id: event.id, network_digest_prefix: @checkout_ip_digest.to_s.first(12) }
      Rails.logger.warn(details.to_json)
      return unless self.class.cap_alert_due?([cap_name, event.id])

      Sentry.capture_message("Checkout network cap denied a buyer", level: :warning,
        fingerprint: ["checkout-network-cap", cap_name], extra: details.except(:event))
    rescue StandardError => e
      Rails.logger.error({ event: "checkout_network_cap_report_failed", error_class: e.class.name }.to_json)
    end

    def enforce_pricing_tier_capacity!(tier, requested_quantity, offer: nil, reserved_seat_quantity: 0)
      reserved_offer_quantity = offer&.pricing_tier_id == tier.id ? offer.quantity : 0
      remaining = [tier.quantity_limit - tier.quantity_sold - tier.inventory_holds.current.sum(:quantity) -
        tier.waitlist_offers.holding_inventory.sum(:quantity) - tier.active_seat_holds_quantity(Time.current) +
        reserved_offer_quantity + reserved_seat_quantity, 0].max
      # The active price changes once a quantity tier is used up.
      @inventory_exhausted = true if requested_quantity == remaining
      return if requested_quantity <= remaining

      noun = "ticket".pluralize(remaining)
      verb = remaining == 1 ? "remains" : "remain"
      raise CheckoutError, "Only #{remaining} #{noun} #{verb} at the #{tier.name} price"
    end

    # Runs under the locks of this event and every included night. One batch
    # of aggregate queries covers all of them (EventCapacity.committed_for_events
    # sums the same rows as committed_for/remaining_for, per event).
    def enforce_event_capacity!(selections, offer: nil, at:)
      return if selections.empty?
      return if @sponsor_comp_context&.correction?

      requested_quantity = selections.sum { |selection| additional_capacity_demand(selection) }

      pass_demand_by_event = Hash.new(0)
      pass_offer_credit = Hash.new(0)
      selections.each do |selection|
        ticket_type = selection[:ticket_type]
        next unless ticket_type.pass?

        ticket_type.included_events.where.not(status: Event::INELIGIBLE_PASS_NIGHT_STATUSES).each do |included_event|
          pass_demand_by_event[included_event] += additional_capacity_demand(selection) * ticket_type.admissions_per_night
          pass_offer_credit[included_event] = offer.quantity * ticket_type.admissions_per_night if offer&.ticket_type_id == ticket_type.id
        end
      end
      committed = EventCapacity.committed_for_events([event, *pass_demand_by_event.keys], at: at)

      if event.max_capacity.present?
        reserved_seats = seat_hold_token.present? ? seat_hold_session_for_checkout.seat_holds.status_active.count : 0
        remaining = [event.max_capacity - (committed.fetch(event.id) - (offer&.quantity || 0)) + reserved_seats, 0].max
        raise StockUnavailable, "Only #{remaining} tickets remain within event capacity" if requested_quantity > remaining

        @inventory_exhausted = true if requested_quantity == remaining
      end

      pass_demand_by_event.each do |included_event, demand|
        next if included_event.max_capacity.blank?

        remaining = [included_event.max_capacity - committed.fetch(included_event.id) + pass_offer_credit[included_event], 0].max
        if demand > remaining
          raise StockUnavailable, "Only #{remaining} spots remain for #{included_event.title}"
        end
        @inventory_exhausted = true if demand == remaining
      end
    end

    def additional_capacity_demand(selection)
      selection[:quantity] - selection[:allocation_draws].values.sum
    end

    def calculate_totals(selections, catalog_selections, settings:)
      ticket_subtotal_cents = selections.sum { |selection| selection[:unit_price_cents] * selection[:quantity] }
      catalog_subtotal_cents = catalog_selections.sum do |selection|
        selection[:unit_price_cents] * selection[:quantity]
      end
      subtotal_cents = ticket_subtotal_cents + catalog_subtotal_cents
      # Commerce::ServiceFee prices each ticket exactly as public listings
      # advertise it: percent of the selected unit price (tier or seat price,
      # before any promo discount) rounded per ticket, plus the flat fee per
      # paid ticket, then the event's buyer share. Free and complimentary
      # tickets carry no fee; a promo-discounted ticket is still a paid ticket.
      # Orders created without a service fee (box office, comps) carry none.
      fee_terms = ServiceFee.terms(settings)
      selections.each do |selection|
        selection[:fee_quote] = if service_fee
          ServiceFee.for_event(event, selection[:unit_price_cents], terms: fee_terms)
        else
          ServiceFee.quote(unit_price_cents: 0, buyer_fee_percent: 0, terms: fee_terms)
        end
      end
      paid_ticket_count = selections.sum { |selection| selection[:unit_price_cents].positive? ? selection[:quantity] : 0 }
      platform_fee_cents = selections.sum { |selection| selection[:fee_quote].platform_fee_cents * selection[:quantity] }
      buyer_fee_cents = selections.sum { |selection| selection[:fee_quote].buyer_fee_cents * selection[:quantity] }
      organizer_fee_cents = platform_fee_cents - buyer_fee_cents
      code = locked_promo_code(selections)
      discount_cents = code ? code[:line_discounts].sum : 0

      {
        subtotal_cents: subtotal_cents,
        ticket_subtotal_cents: ticket_subtotal_cents,
        catalog_subtotal_cents: catalog_subtotal_cents,
        service_fee_cents: buyer_fee_cents,
        platform_fee_cents: platform_fee_cents,
        organizer_fee_cents: organizer_fee_cents,
        discount_cents: discount_cents,
        total_cents: [subtotal_cents + buyer_fee_cents - discount_cents, 0].max,
        promo_code: code&.fetch(:promo),
        promo_line_discounts: code&.fetch(:line_discounts),
        promo_units: code&.fetch(:units),
        promo_ticket_quantity: code&.fetch(:ticket_quantity),
        # Read once with the fee terms so the order's fee and its processing
        # bearer always come from the same settings snapshot. Orders created
        # without a service fee (box office, comps, guest list) earn no fee to
        # cover processing, so the organizer bears it.
        processing_fee_bearer: service_fee ? settings.processing_fee_bearer : "organizer",
        service_fee_percent: settings.service_fee_percent,
        service_fee_flat_cents: settings.service_fee_flat_cents,
        paid_ticket_count: paid_ticket_count
      }
    end

    # Read before any lock: the hidden ticket types the buyer's code unlocks
    # right now (an access code that is active, open and not used up). It only
    # decides whether a hidden type is "not found" to this buyer, so a paused
    # or used-up code cannot probe a hidden type's stock, limits or sale
    # window; locked_promo_code rechecks the code under its row lock. Reading
    # here keeps the event-lock critical section unchanged. A code that exists
    # but cannot be used answers with its own refusal (@code_refusal) for any
    # type the buyer cannot see, which says nothing about hidden types.
    def prefetch_code_unlocks
      return [] unless @enforce_buyer_limits && @promo_code_input.is_a?(String)

      code = PromoCode.normalize(@promo_code_input)
      return [] unless code

      promo = event.promo_codes.find_by(code: code)
      return [] unless promo

      if (reason = promo.unavailable_code)
        @code_refusal = code_refusal_for(reason, promo)
        return []
      end
      return [] unless promo.access?

      @code_unlock_promo_id = promo.id
      promo.promo_code_ticket_types.pluck(:ticket_type_id)
    end

    def code_refusal_for(reason, promo)
      reason == "used_up" && promo ? "Code #{promo.code} is no longer available: it has reached its usage limit" :
        "Promo code is no longer available"
    end

    # The access code was read before this checkout waited for the event
    # lock. If it closed meanwhile (expired, paused, used up, deleted, renamed
    # or turned into a promo code), the hidden types it unlocked are refused
    # with the code's own message here, before any stock or limit check could
    # name them; if its ticket types changed, the current list applies. A
    # plain read: the code row is locked later, at its own rank, by
    # locked_promo_code.
    def recheck_code_unlocks!(ticket_types, offer, at)
      return if @code_unlock_ids.blank? || @code_unlock_promo_id.nil?

      promo = event.promo_codes.find_by(id: @code_unlock_promo_id)
      reason = if promo.nil? || !promo.access? || promo.code != PromoCode.normalize(@promo_code_input)
        "inactive"
      else
        promo.unavailable_code(at: at)
      end
      if reason
        @code_unlock_ids = []
        @code_refusal = code_refusal_for(reason, promo)
      elsif ticket_types.each_value.any? { |ticket_type| ticket_type.hidden? && offer&.ticket_type_id != ticket_type.id }
        @code_unlock_ids = promo.promo_code_ticket_types.pluck(:ticket_type_id)
      end
      ticket_types.each do |ticket_type_id, ticket_type|
        next if buyer_may_see?(ticket_type, offer)

        raise CheckoutError, @code_refusal || "Ticket type #{ticket_type_id} not found for this event"
      end
    end

    def roster_reserved_ticket_type?(ticket_type)
      @roster_reserved_by_ticket_type_id ||= {}
      return @roster_reserved_by_ticket_type_id[ticket_type.id] if @roster_reserved_by_ticket_type_id.key?(ticket_type.id)

      @roster_reserved_by_ticket_type_id[ticket_type.id] = ticket_type.roster_reserved?
    end

    # Public buyers never see a switched-off type, nor a hidden type unless
    # their code unlocks it (or a staff-issued waitlist offer names it). Staff
    # sales see every type and get the on-sale answer for a switched-off one.
    def buyer_may_see?(ticket_type, offer)
      if @enforce_buyer_limits
        return false if roster_reserved_ticket_type?(ticket_type)
      end
      return true unless @enforce_buyer_limits
      return false if ticket_type.switched_off?
      return true unless ticket_type.hidden?

      offer&.ticket_type_id == ticket_type.id || @code_unlock_ids.include?(ticket_type.id)
    end

    # docs/LOCKING.md rank 6: the code row is locked after every ticket type,
    # tier, seat and catalog row, so its caps and per-buyer counts are read
    # while no other checkout or completion can change them.
    def locked_promo_code(selections)
      return if promo_code_id.blank? && @promo_code_input.blank?
      raise CheckoutError, PROMO_CODE_REQUIRED unless @promo_code_input.is_a?(String) && @promo_code_input.strip.present?

      # Same normalization as PromoCode#normalize_code and the validate endpoint.
      promo = event.promo_codes.lock.find_by(code: @promo_code_input.strip.upcase)
      promo = nil if promo && promo_code_id.present? && promo.id.to_s != promo_code_id.to_s
      raise CheckoutError, "Promo code is no longer available" unless promo&.window_open?

      unavailable = "Code #{promo.code} is no longer available: it has reached its usage limit"
      raise CheckoutError, unavailable if promo.max_uses && promo.current_uses >= promo.max_uses

      lines = selections.map do |selection|
        { ticket_type_id: selection[:ticket_type].id, unit_price_cents: selection[:unit_price_cents], quantity: selection[:quantity] }
      end
      if @enforce_buyer_limits
        selections.each do |selection|
          ticket_type = selection[:ticket_type]
          next unless ticket_type.hidden? && !promo.unlocks?(ticket_type.id)
          next if @claimed_offer&.ticket_type_id == ticket_type.id

          raise CheckoutError, "Code #{promo.code} does not unlock #{ticket_type.name}"
        end
      end
      ticket_quantity = promo.eligible_ticket_quantity(lines)
      raise CheckoutError, "Code #{promo.code} does not apply to the selected tickets" if ticket_quantity.zero?

      units = promo.units_for(ticket_quantity)
      if promo.max_uses
        remaining = [promo.max_uses - promo.reserved_and_finalized_uses, 0].max
        if units > remaining
          raise CheckoutError, unavailable if remaining.zero? || !promo.counts_tickets?

          raise CheckoutError, "Only #{remaining} #{"ticket".pluralize(remaining)} left with code #{promo.code}"
        end
      end
      if promo.max_per_buyer
        used = promo.buyer_units(email: buyer_email, user: user)
        if used + units > promo.max_per_buyer
          noun = promo.counts_tickets? ? "ticket".pluralize(promo.max_per_buyer) : "order".pluralize(promo.max_per_buyer)
          raise CheckoutError, "Code #{promo.code} allows #{promo.max_per_buyer} #{noun} per buyer"
        end
      end
      line_discounts = promo.line_discounts(lines)
      raise CheckoutError, "Promo code is no longer available" if promo.promo? && line_discounts.sum.zero?

      { promo: promo, line_discounts: line_discounts, units: units, ticket_quantity: ticket_quantity }
    end

    def create_ledger!(order, selections, catalog_selections, totals, expires_at)
      ticket_subtotals = selections.map { |selection| selection[:unit_price_cents] * selection[:quantity] }
      discounts = totals[:promo_line_discounts] || Array.new(selections.length, 0)
      # Each line carries exactly its own tickets' fees, so a refund of one
      # ticket type returns the fee that was advertised and charged on it.
      buyer_fees = selections.map { |selection| selection[:fee_quote].buyer_fee_cents * selection[:quantity] }
      organizer_fees = selections.map { |selection| selection[:fee_quote].organizer_fee_cents * selection[:quantity] }

      ticket_holds = selections.map.with_index do |selection, index|
        subtotal = ticket_subtotals[index]
        item = order.order_items.create!(
          ticket_type: selection[:ticket_type],
          pricing_tier: selection[:pricing_tier],
          item_kind: :ticket,
          name: selection[:ticket_type].name,
          tier_name: selection[:pricing_tier]&.name,
          unit_price_cents: selection[:unit_price_cents],
          quantity: selection[:quantity],
          subtotal_cents: subtotal,
          discount_cents: discounts[index],
          fee_cents: buyer_fees[index],
          organizer_fee_cents: organizer_fees[index],
          tax_cents: 0,
          organizer_proceeds_cents: [subtotal - discounts[index] - organizer_fees[index], 0].max,
          currency: order.currency,
          metadata: attendee_metadata_for(selection[:ticket_type]),
          face_value_cents: selection[:face_value_cents]
        )
        draws = selection[:allocation_draws]
        hold = order.inventory_holds.create!(
          allocation_drawn: draws.any?,
          order_item: item,
          event: event,
          ticket_type: selection[:ticket_type],
          pricing_tier: selection[:pricing_tier],
          quantity: selection[:quantity],
          expires_at: expires_at
        )
        draws.each do |allocation, allocation_quantity|
          hold.inventory_allocation_draws.create!(inventory_allocation: allocation, quantity: allocation_quantity)
        end
        hold
      end

      catalog_selections.each do |selection|
        catalog_item = selection[:catalog_item]
        subtotal = selection[:unit_price_cents] * selection[:quantity]
        item = order.order_items.create!(
          catalog_item: catalog_item,
          item_kind: catalog_item.kind,
          name: catalog_item.name,
          unit_price_cents: selection[:unit_price_cents],
          quantity: selection[:quantity],
          subtotal_cents: subtotal,
          discount_cents: 0,
          fee_cents: 0,
          organizer_fee_cents: 0,
          tax_cents: 0,
          organizer_proceeds_cents: subtotal,
          currency: order.currency,
          metadata: catalog_item.description.present? ? { "description" => catalog_item.description } : {}
        )
        item.create_catalog_fulfillment! unless catalog_item.donation?
        order.catalog_item_holds.create!(
          order_item: item,
          catalog_item: catalog_item,
          quantity: selection[:quantity],
          expires_at: expires_at
        )
      end

      order.fee_components.create!(
        kind: "platform",
        amount_cents: totals[:platform_fee_cents],
        currency: order.currency,
        estimated: true,
        metadata: {
          percent: totals[:service_fee_percent].to_s,
          flat_cents_per_ticket: totals[:service_fee_flat_cents],
          paid_ticket_count: totals[:paid_ticket_count],
          rounding: ServiceFee::ROUNDING,
          processing_fee_bearer: totals[:processing_fee_bearer],
          fee_policy: event.fee_policy,
          buyer_paid_cents: totals[:service_fee_cents],
          organizer_absorbed_cents: totals[:organizer_fee_cents]
        }
      )
      ticket_holds
    end

    def prepare_registration_input
      raise CheckoutError, "registration_answers must be an object" unless registration_answers.respond_to?(:key?)
      raise CheckoutError, "waiver_acceptances must be an array" unless waiver_acceptances.is_a?(Array)
      raise CheckoutError, "Each waiver acceptance must be an object" unless waiver_acceptances.all? { |value| value.respond_to?(:key?) }

      @ticket_waiver_entries = {}
      @order_waiver_entries = {}
      waiver_acceptances.each do |value|
        waiver_id = Integer(param_value(value, :event_waiver_id).to_s, exception: false)
        raise CheckoutError, "Each waiver acceptance needs an event_waiver_id" unless waiver_id&.positive?

        raw_type_id = param_value(value, :ticket_type_id)
        raw_index = param_value(value, :index)
        if !raw_type_id.nil? || !raw_index.nil?
          ticket_type_id = Integer(raw_type_id.to_s, exception: false)
          index = Integer(raw_index.to_s, exception: false)
          raise CheckoutError, "Each per-ticket waiver entry needs a ticket type and ticket number" unless ticket_type_id&.positive? && index && index >= 0

          slot_key = [ticket_type_id, index, waiver_id]
          raise CheckoutError, "Waiver details were sent twice for the same ticket" if @ticket_waiver_entries.key?(slot_key)

          @ticket_waiver_entries[slot_key] = value
        else
          @order_waiver_entries[waiver_id] = value
        end
      end
    rescue CheckoutError => error
      @registration_input_error = error
    end

    def validate_registration!(selections)
      raise @registration_input_error if @registration_input_error

      questions = event.registration_questions.published.to_a
      cart_ticket_type_ids = selections.map { |selection| selection[:ticket_type].id }
      # Questions limited to other ticket types are neither asked nor stored.
      # Event-wide order questions (blank ticket_type_ids) apply to every order,
      # including catalog-only orders without tickets.
      @order_questions = questions.select do |question|
        question.scope_order? && (question.ticket_type_ids.blank? || question.applies_to_any_ticket_type?(cart_ticket_type_ids))
      end
      @order_questions.each do |question|
        answer = answer_for(question.id)
        unless question.valid_answer?(answer, enforce_required: @require_registration_answers)
          raise CheckoutError, "Invalid answer for #{question.prompt}"
        end
      end
      @attendee_payloads = validated_attendee_payloads(selections, questions.select(&:scope_ticket?))

      # Event attendance waivers apply only to orders containing tickets;
      # standalone donation and merch-only orders do not ask for or require them.
      @published_waivers = selections.any? ? event.event_waivers.published.to_a : []
      @waiver_plans = validated_waiver_plans(selections)
      # Sign-later links are created when the order completes, after payment.
      # Refuse before charging if they could not be created.
      if @waiver_plans.present? && !WaiverSigningLink.configured?
        raise TransientCheckoutError, "Waivers for this event are temporarily unavailable. Please try again later."
      end
    end

    def record_registration!(order)
      @order_questions.each do |question|
        answer = answer_for(question.id)
        next if question.blank_answer?(answer)

        order.registration_responses.create!(
          registration_question: question,
          prompt_snapshot: question.prompt,
          kind_snapshot: RegistrationQuestion.kinds.fetch(question.kind),
          required_snapshot: question.required,
          options_snapshot: question.options,
          answer: { "value" => question.normalized_answer(answer) },
          answered_at: Time.current
        )
      end
    end

    def validated_waiver_plans(selections)
      return {} if @published_waivers.empty?

      now = Time.current
      plans = {}
      expected_keys = []
      valid_slots = Set.new
      applicable_by_ticket_type = {}
      expected_required_ids = Waivers::SignatureValidator.normalize_expected_required_waiver_ids(@expected_required_waiver_ids)
      selections.each do |selection|
        ticket_type = selection[:ticket_type]
        slot_count = selection[:quantity] * ticket_type.admissions_for_pass
        slot_count.times { |index| valid_slots << [ticket_type.id, index] }
        applicable_by_ticket_type[ticket_type.id] = @published_waivers.select { |waiver| waiver.applies_to_ticket_type?(ticket_type.id) }
      end
      applicable_ids_by_ticket_type = applicable_by_ticket_type.transform_values { |waivers| waivers.map(&:id) }
      current_required_ids = applicable_by_ticket_type.values.flatten.select(&:required?).map(&:id).uniq

      selections.each do |selection|
        ticket_type = selection[:ticket_type]
        applicable = applicable_by_ticket_type.fetch(ticket_type.id)
        next if applicable.empty?

        if Order::ROSTER_SOURCES.include?(source.to_s)
          if applicable.any?(&:required?)
            raise CheckoutError, "Required waivers cannot apply to the reserved participant roster ticket type"
          end
          next
        end

        admissions = ticket_type.admissions_for_pass
        plans[ticket_type.id] = Array.new(selection[:quantity] * admissions) do |index|
          slot_attendee = @attendee_payloads&.dig(ticket_type.id, index) || {}
          slot_name = slot_attendee["attendee_name"].presence || (index == 0 ? buyer_name.to_s.squish.presence : nil)
          slot_email = slot_attendee["attendee_email"].presence

          slot_waivers = applicable.filter_map do |waiver|
            expected_keys << [ticket_type.id, index, waiver.id]
            entry = @ticket_waiver_entries[[ticket_type.id, index, waiver.id]]
            legacy = entry.nil? ? @order_waiver_entries[waiver.id] : nil

            if entry.nil? && legacy.nil?
              next unless waiver.required?
              if !@require_registration_answers && (["box_office", "guest_list"] + SPONSOR_PACKAGE_SOURCES).include?(source.to_s)
                next {
                  "event_waiver_id" => waiver.id,
                  "mode" => "sign_later",
                  "participant_name" => slot_name,
                  "participant_email" => slot_email || buyer_email.to_s.strip.downcase
                }
              end

              code = stale_waiver_submission?(applicable_ids_by_ticket_type, valid_slots,
                current_required_ids: current_required_ids, expected_required_ids: expected_required_ids) ? "waiver_version_mismatch" : "waiver_validation_failed"
              raise CheckoutError.new("You must accept the current version of #{waiver.title}", code: code)
            end

            if entry
              validate_per_ticket_waiver_entry!(waiver, entry, slot_name: slot_name, slot_email: slot_email, now: now)
            else
              validate_legacy_waiver_entry!(waiver, legacy, slot_name: slot_name, slot_email: slot_email)
            end
          end

          { "waivers" => slot_waivers }
        end
      end

      extra_keys = @ticket_waiver_entries.keys - expected_keys
      if extra_keys.any?
        if extra_keys.all? { |ticket_type_id, index, waiver_id| valid_slots.include?([ticket_type_id, index]) && obsolete_event_waiver_id?(waiver_id) }
          raise CheckoutError.new("Waiver details do not match the tickets in this order", code: "waiver_version_mismatch")
        end

        raise CheckoutError, "Waiver details do not match the tickets in this order"
      end

      plans
    end

    def stale_waiver_submission?(applicable_ids_by_ticket_type, valid_slots, current_required_ids:, expected_required_ids:)
      return true if !expected_required_ids.nil? && (current_required_ids - expected_required_ids).any?

      @ticket_waiver_entries.each_key.any? do |ticket_type_id, index, waiver_id|
        valid_slots.include?([ticket_type_id, index]) &&
          !applicable_ids_by_ticket_type.fetch(ticket_type_id, []).include?(waiver_id) &&
          obsolete_event_waiver_id?(waiver_id)
      end || (@order_waiver_entries.keys - applicable_ids_by_ticket_type.values.flatten).any? do |waiver_id|
        obsolete_event_waiver_id?(waiver_id)
      end
    end

    def obsolete_event_waiver_id?(waiver_id)
      return false unless waiver_id&.positive?

      event_waiver_ids.include?(waiver_id)
    end

    def event_waiver_ids
      @event_waiver_ids ||= event.event_waivers.pluck(:id)
    end

    def validate_per_ticket_waiver_entry!(waiver, entry, slot_name:, slot_email:, now:)
      mode = (param_value(entry, :mode).presence || "sign_now").to_s
      raise CheckoutError, "Invalid waiver signing mode for #{waiver.title}" unless %w[sign_now sign_later].include?(mode)

      if mode == "sign_later"
        supplied_version = param_value(entry, :version)
        if supplied_version.present?
          version = supplied_version.is_a?(String) || supplied_version.is_a?(Numeric) ? supplied_version.to_s : nil
          unless version && ActiveSupport::SecurityUtils.secure_compare(waiver.version, version)
            raise CheckoutError.new(
              "You must accept the current version of #{waiver.title}",
              code: version ? "waiver_version_mismatch" : "waiver_validation_failed"
            )
          end
        end

        raw_name = param_value(entry, :participant_name)
        raise CheckoutError, "Waiver participant name must be text" if !raw_name.nil? && !raw_name.is_a?(String)

        raw_email = param_value(entry, :participant_email)
        raise CheckoutError, "Waiver participant email must be text" if !raw_email.nil? && !raw_email.is_a?(String)

        participant_name = raw_name&.squish.presence || slot_name
        participant_email = raw_email&.strip&.downcase.presence || slot_email || buyer_email.to_s.strip.downcase
        if participant_email.present? && (participant_email.length > 254 || !participant_email.match?(RegistrationQuestion::EMAIL_FORMAT))
          raise CheckoutError, "Enter a valid participant email for #{waiver.title}"
        end

        {
          "event_waiver_id" => waiver.id,
          "mode" => "sign_later",
          "participant_name" => participant_name,
          "participant_email" => participant_email
        }
      else
        validated = Waivers::SignatureValidator.validate!(
          waiver: waiver,
          entry: entry,
          event: event,
          fallback_participant_name: slot_name,
          at: now
        )
        validated.merge(
          "mode" => "sign_now",
          "accepted_at" => now.iso8601(6),
          "ip_address" => @request_ip,
          "user_agent" => @request_user_agent
        )
      end
    rescue Waivers::SignatureValidator::ValidationError => e
      raise CheckoutError.new(e.message, code: e.code)
    end

    # An old-format order-level entry [{event_waiver_id, version}] counts only
    # as the buyer's acknowledgement at order terms. Never invent a participant
    # signature or force is_minor=false: every waiver-required ticket gets a
    # sign-later link and stays pending until someone actually signs.
    def validate_legacy_waiver_entry!(waiver, entry, slot_name:, slot_email:)
      raw_version = param_value(entry, :version)
      version = raw_version.is_a?(String) || raw_version.is_a?(Numeric) ? raw_version.to_s : ""
      if version.blank?
        raise CheckoutError.new("You must accept the current version of #{waiver.title}", code: "waiver_validation_failed")
      end
      unless ActiveSupport::SecurityUtils.secure_compare(waiver.version, version)
        raise CheckoutError.new("You must accept the current version of #{waiver.title}", code: "waiver_version_mismatch")
      end

      {
        "event_waiver_id" => waiver.id,
        "mode" => "sign_later",
        "participant_name" => slot_name,
        "participant_email" => slot_email || buyer_email.to_s.strip.downcase
      }
    end

    def answer_for(question_id)
      registration_answers[question_id] || registration_answers[question_id.to_s]
    end

    # Validates per-ticket details for each cart line that collects them and
    # returns { ticket_type_id => [attendee, ...] } in ticket order. The result
    # is stored on the order item so the tickets issued later (including after
    # an asynchronous card payment) carry exactly what the buyer entered.
    def validated_attendee_payloads(selections, ticket_questions)
      raise CheckoutError, "attendee_assignments must be an array" unless @attendee_assignments.is_a?(Array)

      admissions_by_type = selections.to_h { |selection| [selection[:ticket_type].id, selection[:ticket_type].admissions_for_pass] }
      supplied = {}
      @attendee_assignments.each do |assignment|
        raise CheckoutError, "Each attendee entry must be an object" unless assignment.respond_to?(:key?)

        ticket_type_id = Integer(param_value(assignment, :ticket_type_id).to_s, exception: false)
        index = Integer(param_value(assignment, :index).to_s, exception: false)
        raise CheckoutError, "Each attendee entry needs a ticket type and ticket number" unless ticket_type_id && index && index >= 0
        raise CheckoutError, "Attendee details were sent twice for the same ticket" if supplied.key?([ticket_type_id, index])

        if assignment.key?(:admissions_per_night) || assignment.key?("admissions_per_night")
          grouping = Integer(param_value(assignment, :admissions_per_night).to_s, exception: false)
          unless grouping && admissions_by_type[ticket_type_id] == grouping
            raise AttendeeGroupingChanged, I18n.t("passes.checkout.attendee_grouping_changed")
          end
        end

        supplied[[ticket_type_id, index]] = assignment
      end

      payloads = {}
      expected = []
      selections.each do |selection|
        ticket_type = selection[:ticket_type]
        questions = ticket_questions.select { |question| question.applies_to_ticket_type?(ticket_type.id) }
        next unless ticket_type.collects_attendee_name? || questions.any?

        admissions = ticket_type.admissions_for_pass
        payloads[ticket_type.id] = Array.new(selection[:quantity] * admissions) do |index|
          primary = (index % admissions).zero?
          next {} unless ticket_type.collects_attendee_name? || primary

          expected << [ticket_type.id, index]
          attendee_payload(ticket_type, index, supplied.fetch([ticket_type.id, index], {}),
            primary ? questions : [], required: primary && @require_registration_answers)
        end
      end
      raise CheckoutError, "Attendee details do not match the tickets in this order" if (supplied.keys - expected).any?

      payloads
    end

    def attendee_payload(ticket_type, index, assignment, questions, required:)
      label = "#{ticket_type.name} ticket ##{index + 1}"
      name = attendee_text(assignment, :attendee_name, label)&.squish.presence if ticket_type.collects_attendee_name?
      email = attendee_text(assignment, :attendee_email, label)&.strip&.downcase.presence if ticket_type.collects_attendee_email?
      if ticket_type.collects_attendee_name?
        raise CheckoutError, "Enter the attendee's full name for #{label}" if name.nil? && required
        raise CheckoutError, "The attendee name for #{label} is too long" if name && name.length > 120
      end
      if ticket_type.collects_attendee_email?
        raise CheckoutError, "Enter the attendee's email for #{label}" if email.nil? && required
        if email && (email.length > 254 || !email.match?(RegistrationQuestion::EMAIL_FORMAT))
          raise CheckoutError, "Enter a valid attendee email for #{label}"
        end
      end

      raw_answers = param_value(assignment, :registration_answers) || {}
      raise CheckoutError, "Answers for #{label} must be an object" unless raw_answers.respond_to?(:key?)

      answers = questions.filter_map do |question|
        value = param_value(raw_answers, question.id)
        unless question.valid_answer?(value, enforce_required: @require_registration_answers)
          raise CheckoutError, "Invalid answer for #{question.prompt} (#{label})"
        end
        next if question.blank_answer?(value)

        { "question_id" => question.id, "prompt" => question.prompt, "kind" => question.kind,
          "required" => question.required, "options" => question.options, "value" => question.normalized_answer(value) }
      end
      { "attendee_name" => name, "attendee_email" => email, "answers" => answers }
    end

    # Names and emails must be JSON strings; a boolean or list is never
    # coerced into text.
    def attendee_text(assignment, key, label)
      value = param_value(assignment, key)
      return if value.nil?
      raise CheckoutError, "The attendee details for #{label} must be text" unless value.is_a?(String)

      value
    end

    def attendee_metadata_for(ticket_type)
      metadata = {}
      attendees = @attendee_payloads&.fetch(ticket_type.id, nil)
      metadata["attendees"] = attendees if attendees
      waiver_plans = @waiver_plans&.fetch(ticket_type.id, nil)
      metadata["waiver_plans"] = waiver_plans if waiver_plans
      metadata
    end

    # Reads a string- or symbol-keyed hash (or request parameters) without
    # losing a false checkbox answer.
    def param_value(hash, key)
      return hash[key] if hash.key?(key)
      return hash[key.to_s] if hash.key?(key.to_s)

      hash[key.to_sym] if key.respond_to?(:to_sym) && hash.key?(key.to_sym)
    end

    def locked_promoter
      return if referral_code.blank?

      # Unknown or paused ?ref= codes must never block a buyer's checkout.
      event.promoters.lock.find_by(code: referral_code.to_s.strip.upcase, active: true)
    end

    def record_referral!(order, promoter)
      return unless promoter

      # Snapshot the locked promoter's rate (p1.14): a later rate edit never
      # changes commission on this sale, and `OrderLifecycle` reads the
      # snapshot at first earning. A still-uncompleted legacy attribution
      # with a NULL snapshot earns at the promoter's current rate.
      order.create_referral_attribution!(
        promoter: promoter,
        code_snapshot: promoter.code,
        commission_bps_snapshot: promoter.commission_bps,
        source: attribution_value(:source),
        medium: attribution_value(:medium),
        campaign: attribution_value(:campaign),
        attributed_at: Time.current
      )
    end

    def attribution_value(key)
      (attribution[key] || attribution[key.to_s]).to_s.strip.presence&.first(255)
    end

    def record_acquisition!(order)
      return if order.source == "box_office" || SPONSOR_PACKAGE_SOURCES.include?(order.source) || order.roster_order?

      # A blank code matches nothing, so it is not looked up.
      referral_code = attribution_value(:event_referral_code).to_s.upcase
      distribution_code = attribution_value(:distribution_code).to_s.upcase
      event_referral = EventReferral.find_by(code: referral_code, event: event, active: true) if referral_code.present?
      link = DistributionLink.available.find_by(code: distribution_code, event: event) if !event_referral && distribution_code.present?
      visitor_hash = begin
        Marketplace::VisitorIdentity.hash(attribution_value(:anonymous_id))
      rescue Marketplace::VisitorIdentity::InvalidIdentifier
        OpenSSL::HMAC.hexdigest("SHA256", Rails.application.secret_key_base, "order/#{order.id}")
      end
      source_value, medium_value, campaign_value = acquisition_values(link, event_referral)

      record = AcquisitionAttribution.create!(
        order: order,
        distribution_link: link,
        event_referral: event_referral,
        visitor_hash: visitor_hash,
        source: source_value,
        medium: medium_value,
        campaign: campaign_value,
        attributed_at: Time.current
      )
      order.association(:acquisition_attribution).target = record
    end

    def acquisition_values(link, event_referral)
      return ["user_referral", "share", event_referral.code] if event_referral
      return [link.distribution_partner.kind, "partner", link.campaign] if link

      [tracking_value(:source) || "direct", tracking_value(:medium) || "none", tracking_value(:campaign)]
    end

    def tracking_value(key)
      value = attribution_value(key)&.first(100)
      value if value&.match?(/\A[a-zA-Z0-9._-]+\z/)
    end

    # Every coded order reserves its units, including an access code with no
    # discount, so its caps count it.
    def reserve_promo!(order, totals, expires_at)
      return unless totals[:promo_code]

      order.create_promo_redemption!(
        promo_code: totals[:promo_code],
        status: :reserved,
        discount_cents: totals[:discount_cents],
        units: totals[:promo_units],
        ticket_quantity: totals[:promo_ticket_quantity],
        expires_at: expires_at
      )
    end

    def create_provider_payment!(order, payment)
      return unless payment&.provider == "stripe" && payment.pending?

      intent = nil
      policy_error = nil
      previously_unknown = false
      lease_token = SecureRandom.uuid
      action = Order.transaction do
        # Commit one setup owner before network activity. Same-key retries must
        # not compete at Stripe, and cancellation/expiry must not wait on HTTP.
        order.lock!
        payment.lock!
        next :done unless order.pending? && payment.pending?
        next :expire if order.expires_at.present? && order.expires_at <= Time.current
        next :recover if payment.provider_payment_id.present?

        payload = payment.provider_payload.to_h
        if payload["setup_lease_expires_at"].present? && Time.iso8601(payload["setup_lease_expires_at"]) > Time.current
          raise CheckoutError, "Payment setup is still in progress; retry the original checkout request"
        end
        previously_unknown = payload["setup_attempted_at"].present? || payment.failure_code == "payment_setup_result_unknown"
        payment.update!(provider_payload: payload.merge("setup_lease_token" => lease_token,
          "setup_lease_expires_at" => SETUP_LEASE_DURATION.from_now.iso8601(6),
          "setup_attempted_at" => payload["setup_attempted_at"] || Time.current.iso8601(6)))
        :create
      end
      return PaymentRecovery.call(order: order).payment_intent if action == :recover
      if action == :expire
        OrderLifecycle.expire!(order)
        return
      end
      return unless action == :create

      intent = Timeout.timeout(PROVIDER_REQUEST_TIMEOUT) do
        StripeService.create_payment_intent(order, idempotency_key: payment.idempotency_key, payment: payment)
      end
      disposition = Order.transaction do
        order.lock!
        payment.lock!
        unless payment.provider_payload.to_h["setup_lease_token"] == lease_token
          raise CheckoutError, "Payment setup ownership changed; retry the original checkout request"
        end
        payment.update!(provider_payment_id: intent.id,
          provider_payload: payment.provider_payload.to_h.except("setup_lease_token", "setup_lease_expires_at")
            .merge("client_secret_present" => intent.client_secret.present?),
          failure_code: nil, failure_message: nil)
        order.update!(stripe_payment_intent_id: intent.id)
        next :cancel unless order.pending? && payment.pending?
        next :expire if order.expires_at.present? && order.expires_at <= Time.current

        unless payment.provider_environment == "simulate" || StripeService.card_only_intent?(intent)
          StripeService.record_card_policy_mismatch!(payment)
          policy_error = "Payment method configuration needs support review; retry your saved checkout instead of creating another order"
        end
        :ready
      end
      if disposition == :cancel
        cancel_unattached_provider_payment!(order, payment, intent, OrderLifecycle::InvalidTransition.new("Reservation released during setup"))
        return
      elsif disposition == :expire
        OrderLifecycle.expire!(order)
        return
      end
      raise CheckoutError, policy_error if policy_error

      intent if order.reload.pending? && payment.reload.pending?
    rescue ActiveRecord::ActiveRecordError => e
      raise CheckoutError, "Saved payment recovery is unavailable; retry the original checkout request" unless action == :create

      cancel_unattached_provider_payment!(order, payment, intent, e)
      finish_failed_provider_setup!(order, payment, lease_token, e, rejected: true)
      raise CheckoutError, "Payment setup failed"
    rescue Stripe::InvalidRequestError, Stripe::CardError, StripeService::PaymentError => e
      finish_failed_provider_setup!(order, payment, lease_token, e, rejected: !previously_unknown)
      message = previously_unknown ? "Payment setup result is unknown; retry the original checkout request" : "Payment setup failed"
      raise CheckoutError, message
    rescue Stripe::StripeError, IOError, Timeout::Error => e
      finish_failed_provider_setup!(order, payment, lease_token, e, rejected: false)
      raise CheckoutError, "Payment setup result is unknown; retry the original checkout request"
    end

    def finish_failed_provider_setup!(order, payment, lease_token, error, rejected:)
      fail_order = false
      Order.transaction do
        order.lock!
        payment.lock!
        payload = payment.provider_payload.to_h
        next unless payment.provider_payment_id.blank? && payload["setup_lease_token"] == lease_token

        payment.update!(provider_payload: payload.except("setup_lease_token", "setup_lease_expires_at"))
        if rejected
          fail_order = true
        elsif order.pending? && payment.pending?
          payment.update!(failure_code: "payment_setup_result_unknown", failure_message: error.message)
        end
      end
      if fail_order
        OrderLifecycle.fail!(order, payment: payment, failure_code: "payment_setup_failed", failure_message: error.message,
          reason: "payment_setup_failed")
      end
    end

    def cancel_unattached_provider_payment!(order, payment, intent, attachment_error)
      return unless intent&.id

      Timeout.timeout(PROVIDER_REQUEST_TIMEOUT) do
        StripeService.cancel_payment_intent(intent.id, idempotency_key: "cancel:payment-setup:#{payment.id}", payment: payment)
      end
    rescue Stripe::StripeError, StripeService::PaymentError, IOError, Timeout::Error => e
      ReconciliationException.create!(
        order: order,
        payment: payment,
        code: "provider_payment_orphaned",
        details: {
          provider_payment_id: intent.id,
          attachment_error_class: attachment_error.class.name,
          cancellation_error_class: e.class.name
        }
      )
      Sentry.capture_exception(e)
    end
  end
end

# frozen_string_literal: true

require "timeout"
require "uri"

module Commerce
  class OnlineDoorSale
    class Unavailable < StandardError
      attr_accessor :terminal_failure
    end
    class ProviderUnknown < StandardError
      attr_accessor :order_id
    end
    class AlreadyPaid < StandardError
      attr_reader :order

      def initialize(order)
        @order = order
        super("Stripe already received payment for this sale.")
      end
    end

    PROVIDER_TIMEOUT = 15.seconds
    SETUP_LEASE_DURATION = 30.seconds

    def self.buyer_email(order)
      order.buyer_email unless order.buyer_email.downcase.end_with?("@boxoffice.local")
    end

    def self.link_available?(order)
      order&.pending? && order.online_door_card? && order.expires_at&.future? &&
        order.payments.sole.stripe_checkout_url.present?
    end

    def self.call(**arguments)
      new(**arguments).call
    end

    def initialize(event:, user:, parameters:, idempotency_key:)
      @event = event
      @user = user
      @parameters = parameters.to_h.deep_stringify_keys
      @key = idempotency_key
    end

    def call
      validate_request!
      key_digest = Digest::SHA256.hexdigest("online-door/#{key}")
      request_digest = CheckoutAttempt.fingerprint(event_id: event.id, seller_id: user.id, parameters: parameters)
      claim = CheckoutAttempt.claim!(key_digest: key_digest, request_digest: request_digest)
      order = claim.attempt.order
      unless order
        begin
          unless event.online_door_card_enabled? && StripeService.payment_enabled? &&
              (!Rails.env.local? || StripeService.payment_mode == "test")
            raise Unavailable, "Online door card sales are unavailable for this event."
          end
          if (paid_order = matching_paid_checkout)
            unless claim.attempt.reject!(claim.lease_token)
              raise CheckoutAttempt::Conflict, "Checkout ownership changed; retry the original checkout request"
            end
            raise AlreadyPaid.new(paid_order)
          end
          order = reserve!(claim, key_digest, request_digest)
        rescue OrderCreator::CheckoutError, Unavailable, StripeService::PaymentError, ProviderUnknown => e
          rejected = claim.attempt.reject!(claim.lease_token)
          if rejected && e.respond_to?(:terminal_failure=) && !e.is_a?(ProviderUnknown)
            e.terminal_failure = true
          end
          raise
        end
      end
      unless order.online_door_card? && order.event_id == event.id && order.sold_by_id == user.id
        raise CheckoutAttempt::Conflict.new("This checkout belongs to a different sale.", recovery_required: false)
      end

      provider_paid = if order.pending? && order.expires_at&.future?
        open_session!(order) if event.reload.online_door_card_enabled?
        false
      elsif !self.class.provider_closed?(order) && (order.pending? || order.expired? || order.cancelled?) &&
          order.payments.sole.stripe_checkout_session_id.blank?
        self.class.provider_paid?(order)
      end
      order.reload
      raise AlreadyPaid.new(order) if provider_paid

      order
    rescue ProviderUnknown => e
      e.order_id ||= order&.id
      raise
    end

    # A read from Stripe can warn staff, but only a signed webhook can settle
    # this payment, issue tickets, or start the late-capture refund.
    def self.provider_paid?(order, deadline: nil)
      return false unless order.pending? || order.expired? || order.cancelled?

      payment = order.payments.sole
      return false if !setup_attempted?(payment) && payment.provider_payment_id.blank?

      budget = deadline ? deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC) : PROVIDER_TIMEOUT
      raise Timeout::Error unless budget.positive?

      checked_at = Time.current
      session = Timeout.timeout(budget) { lookup_session!(payment) }
      unless session
        confirm_session_absent!(payment, checked_at: checked_at)
        OrderLifecycle.expire!(order) if order.pending?
        return false
      end

      case session.status
      when "complete"
        unless session.payment_status == "paid"
          raise StripeService::PaymentError, "Stripe has not confirmed payment for the completed checkout"
        end
        remember_session!(order, payment, session) if payment.stripe_checkout_session_id.blank?
        true
      when "expired"
        unless session.payment_status == "unpaid"
          raise StripeService::PaymentError, "Stripe has not confirmed that the expired checkout was unpaid"
        end
        unless record_session_closed!(payment, session_id: session.id)
          raise StripeService::PaymentError, "A different Stripe checkout is already attached"
        end
        OrderLifecycle.expire!(order, provider_expired: true) if order.pending?
        false
      when "open"
        remember_session!(order, payment, session) if payment.stripe_checkout_session_id.blank?
        unless order.pending? && order.expires_at&.future?
          raise StripeService::PaymentError, "Stripe has not closed the expired reservation"
        end
        false
      else
        raise StripeService::PaymentError, "Stripe did not return a recognized checkout status"
      end
    rescue Stripe::StripeError, StripeService::PaymentError, IOError, Timeout::Error
      error = ProviderUnknown.new("Could not confirm the saved payment with Stripe. Check its status before charging again.")
      error.order_id = order.id
      raise error
    end

    def self.lookup_session!(payment)
      if Rails.env.local? && payment.provider_environment != "test"
        raise StripeService::PaymentError, "Stripe payment cannot be checked from this environment"
      end

      session = if payment.stripe_checkout_session_id.present?
        StripeService.retrieve_door_checkout_session(payment)
      else
        found = StripeService.find_door_checkout_session(payment)
        return nil unless found

        found
      end
      unless session && session.id.to_s.match?(/\Acs_#{payment.provider_environment}_[a-zA-Z0-9]+\z/) &&
          (payment.stripe_checkout_session_id.blank? || session.id == payment.stripe_checkout_session_id) &&
          session.livemode == (payment.provider_environment == "live") &&
          session.amount_total == payment.amount_cents && session.currency == payment.currency
        raise StripeService::PaymentError, "Stripe checkout could not be verified"
      end
      session
    end

    def self.setup_hold_deadline(order)
      # Release clears expires_at. Order creation follows expiry calculation,
      # so the original 35-minute deadline is at or before this fallback.
      order.expires_at || order.created_at + OrderCreator::ONLINE_DOOR_HOLD_DURATION
    end

    def self.confirm_session_absent!(payment, checked_at:)
      # A search begun while creation was possible cannot establish absence.
      unless checked_at >= setup_hold_deadline(payment.order)
        raise StripeService::PaymentError, "Stripe checkout could not be found before the hold expired"
      end

      payment.with_lock do
        payload = payment.provider_payload.to_h
        lease_deadline = payload["door_checkout_setup_lease_expires_at"]
        if payment.stripe_checkout_session_id.present? || payment.provider_payment_id.present? ||
            (lease_deadline && Time.iso8601(lease_deadline) > checked_at)
          raise StripeService::PaymentError, "Stripe checkout setup changed during recovery"
        end

        # The fixed expires_at is already past. Stripe requires at least 30
        # minutes until expiry for a new Session, even if the key is ever pruned.
        payment.update!(provider_payload: payload.merge("door_checkout_session_status" => "never_created"))
      end
    end

    def self.remember_session!(order, payment, session)
      order.with_lock do
        payment.lock!
        if payment.stripe_checkout_session_id.present? && payment.stripe_checkout_session_id != session.id
          raise StripeService::PaymentError, "A different Stripe checkout is already attached"
        end
        next if payment.stripe_checkout_session_id.present?

        url = session.url if session.status == "open" && order.pending? && order.expires_at&.future? &&
          session.expires_at == order.expires_at.to_i && checkout_url?(session.url)
        payment.update!(stripe_checkout_session_id: session.id, stripe_checkout_url: url)
      end
    end

    def self.record_session_closed!(payment, session_id:)
      return false unless payment && session_id.present?

      payment.with_lock do
        next false if payment.stripe_checkout_session_id.present? && payment.stripe_checkout_session_id != session_id

        payload = payment.provider_payload.to_h
        payment.update!(
          stripe_checkout_session_id: session_id,
          stripe_checkout_url: nil,
          provider_payload: closure_payload(payload, session_id)
        )
        true
      end
    end

    def self.closure_payload(payload, session_id)
      payload.merge(
        "door_checkout_session_status" => "expired",
        "door_checkout_closed_session_id" => session_id,
        "door_checkout_session_closed_at" => payload["door_checkout_session_closed_at"] || Time.current.iso8601
      )
    end

    def self.setup_attempted?(payment)
      payment.stripe_checkout_session_id.present? || payment.provider_payload.to_h["door_checkout_setup_attempted_at"].present?
    end

    def self.provider_closed?(order)
      payments = order.payments.to_a
      return false if payments.empty?

      payments.all? do |payment|
        payload = payment.provider_payload.to_h
        session_closed = payment.stripe_checkout_session_id.present? && payload["door_checkout_session_status"] == "expired" &&
          payload["door_checkout_closed_session_id"] == payment.stripe_checkout_session_id
        never_attempted = !setup_attempted?(payment) && payment.provider_payment_id.blank?
        never_created = payload["door_checkout_session_status"] == "never_created" &&
          payment.stripe_checkout_session_id.blank? && payment.provider_payment_id.blank?
        session_closed || never_attempted || never_created
      end
    end

    def self.cancel!(order)
      payment = order.payments.sole
      return order unless order.pending?

      if payment.stripe_checkout_session_id
        session = Timeout.timeout(PROVIDER_TIMEOUT) do
          StripeService.expire_door_checkout_session(payment: payment, session_id: payment.stripe_checkout_session_id)
        end
        unless session.id == payment.stripe_checkout_session_id && session.livemode == (payment.provider_environment == "live")
          raise ProviderUnknown, "Stripe could not confirm which checkout was closed. Retry this sale."
        end
        # A completed session waits for its signed payment webhook.
        if session.status == "complete"
          payment.update!(stripe_checkout_url: nil)
          return order.reload
        end
        raise ProviderUnknown, "Stripe did not confirm cancellation. Retry this sale." unless session.status == "expired" && session.payment_status == "unpaid"

        record_session_closed!(payment, session_id: session.id)
      end

      OrderLifecycle.cancel!(order, reason: "box_office_cancelled", closed_checkout_session_id: payment.stripe_checkout_session_id)
      order.reload
    rescue OrderLifecycle::InvalidTransition
      order.reload
      # The in-flight create may have saved its Session just before we locked
      # the order. Close that Session before releasing the reservation.
      if order.pending? && payment.stripe_checkout_session_id.nil? && order.payments.sole.stripe_checkout_session_id.present?
        return cancel!(order)
      end

      order
    rescue Stripe::StripeError, StripeService::PaymentError, IOError, Timeout::Error
      raise ProviderUnknown, "Could not confirm cancellation. Keep this sale open and try again."
    end

    def self.checkout_url?(value)
      uri = URI.parse(value.to_s)
      uri.is_a?(URI::HTTPS) && uri.host == "checkout.stripe.com" && uri.port == 443 &&
        uri.userinfo.nil? && uri.path.start_with?("/c/pay/")
    rescue URI::InvalidURIError
      false
    end

    private

    attr_reader :event, :user, :parameters, :key

    def matching_paid_checkout
      quantities = parameters.fetch("line_items").each_with_object(Hash.new(0)) do |line, counts|
        counts[line["ticket_type_id"].to_i] += line["quantity"].to_i
      end
      requested_session = Seating::Credential.find_session(parameters["seat_hold_token"]) if parameters["seat_hold_token"].present?
      requested_seats = requested_session&.seat_holds&.pluck(:event_seat_id)&.sort
      email = parameters["buyer_email"].to_s.strip.downcase.presence
      cutoff = OrderCreator::ONLINE_DOOR_HOLD_DURATION.ago
      recent = event.orders.where(sold_by: user, source: "box_office", payment_method: Order::ONLINE_DOOR_CARD_METHODS,
        status: [:pending, :expired])
        .where("orders.expires_at >= :cutoff OR orders.expired_at >= :cutoff", cutoff: cutoff)
        .order(id: :desc)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + PROVIDER_TIMEOUT
      recent.find do |previous|
        next false unless self.class.buyer_email(previous) == email &&
          previous.order_items.item_ticket.group(:ticket_type_id).sum(:quantity) == quantities
        next false unless previous.seat_hold_session&.seat_holds&.pluck(:event_seat_id)&.sort == requested_seats
        next false if self.class.provider_closed?(previous)

        self.class.provider_paid?(previous, deadline: deadline)
      end
    end

    def validate_request!
      unless key.to_s.match?(/\Abox-office-[a-zA-Z0-9-]{16,100}\z/)
        raise OrderCreator::CheckoutError, "A valid Idempotency-Key is required."
      end
      unless Order::ONLINE_DOOR_CARD_METHODS.include?(parameters["payment_method"])
        raise OrderCreator::CheckoutError, "Choose how the buyer will pay."
      end
      unless parameters["line_items"].is_a?(Array) && parameters["line_items"].any?
        raise OrderCreator::CheckoutError, "Select at least one ticket."
      end
      email = parameters["buyer_email"].to_s.strip
      if email.present? && (email.bytesize > 254 || !URI::MailTo::EMAIL_REGEXP.match?(email) || email.downcase.end_with?("@boxoffice.local"))
        raise OrderCreator::CheckoutError, "Enter a valid buyer email."
      end
    end

    def reserve!(claim, key_digest, request_digest)
      resolved_location = event.resolve_box_office_location(parameters["sales_location"])
      if resolved_location.nil?
        raise OrderCreator::CheckoutError, "Unknown sales location for this event."
      end

      OrderCreator.call(
        event: event, sold_by: user, line_items: parameters.fetch("line_items"),
        buyer_name: parameters["buyer_name"].presence || "Walk-in",
        buyer_email: parameters["buyer_email"].to_s.strip.downcase.presence || "walkin-#{SecureRandom.hex(8)}@boxoffice.local",
        buyer_phone: parameters["buyer_phone"], seat_hold_token: parameters["seat_hold_token"],
        expected_total_cents: parameters["expected_total_cents"],
        registration_answers: parameters["registration_answers"],
        source: "box_office", payment_method: parameters.fetch("payment_method"), payment_provider: "stripe",
        sales_location: resolved_location,
        payment_required: true, service_fee: true, checkout_attempt: claim.attempt,
        checkout_key_digest: key_digest, checkout_request_digest: request_digest, checkout_lease_token: claim.lease_token
      ).order
    end

    def open_session!(order)
      payment = order.payments.sole
      expires_at = order.expires_at
      return unless order.pending? && expires_at&.future? && payment.stripe_checkout_session_id.nil?

      # This lease only serializes setup. The Stripe key remains bound to the
      # payment and the request stays unchanged if the owner crashes or times out.
      lease = claim_setup!(order, payment, expires_at)
      return unless lease

      session = Timeout.timeout(PROVIDER_TIMEOUT) do
        StripeService.create_door_checkout_session(payment: payment, line_items: checkout_lines(order), expires_at: expires_at)
      end
      persist_session!(order, payment, session, expires_at, lease)
      OrderLifecycle.expire!(order, provider_expired: true) if session.status == "expired" && session.payment_status == "unpaid"
    rescue Stripe::StripeError, StripeService::PaymentError, IOError, Timeout::Error
      raise ProviderUnknown, "Stripe setup could not be confirmed. Retry this saved sale."
    ensure
      release_setup!(payment, lease) if lease
    end

    def claim_setup!(order, payment, expires_at)
      order.with_lock do
        return unless order.pending? && order.expires_at == expires_at && expires_at.future?

        payment.lock!
        payload = payment.provider_payload.to_h
        deadline = payload["door_checkout_setup_lease_expires_at"]
        return if payment.stripe_checkout_session_id.present? || (deadline && Time.iso8601(deadline).future?)

        # The provider requires new Sessions to expire at least 30 minutes out.
        # A later retry may still replay a previously attempted Stripe request.
        attempted_at = payload["door_checkout_setup_attempted_at"]
        if attempted_at.blank? && expires_at < 31.minutes.from_now
          raise ProviderUnknown, "The payment link was never opened. Cancel this sale and start again."
        end
        lease = SecureRandom.uuid
        payment.update!(provider_payload: payload.merge(
          "door_checkout_setup_attempted_at" => attempted_at || Time.current.iso8601,
          "door_checkout_setup_lease" => lease,
          "door_checkout_setup_lease_expires_at" => SETUP_LEASE_DURATION.from_now.iso8601(6)
        ))
        lease
      end
    end

    def release_setup!(payment, lease)
      payment.with_lock do
        payload = payment.provider_payload.to_h
        if payload["door_checkout_setup_lease"] == lease
          payment.update!(provider_payload: payload.except("door_checkout_setup_lease", "door_checkout_setup_lease_expires_at"))
        end
      end
    end

    def persist_session!(order, payment, session, expires_at, lease)
      unless session.id.to_s.match?(/\Acs_#{payment.provider_environment}_[a-zA-Z0-9]+\z/) &&
          session.livemode == (payment.provider_environment == "live") &&
          session.amount_total == payment.amount_cents && session.currency == payment.currency &&
          session.expires_at == expires_at.to_i
        raise ProviderUnknown, "Stripe returned a checkout that could not be verified. Contact support."
      end
      url = session.url if session.status == "open"
      if session.status == "open" && !self.class.checkout_url?(url)
        raise ProviderUnknown, "Stripe did not return a verified checkout URL. Contact support."
      end

      order.with_lock do
        payment.lock!
        if payment.provider_payload.to_h["door_checkout_setup_lease"] != lease
          raise ProviderUnknown, "Stripe setup is being recovered. Refresh this saved sale."
        end
        if payment.stripe_checkout_session_id && payment.stripe_checkout_session_id != session.id
          raise ProviderUnknown, "Stripe returned a different checkout. Contact support."
        end
        payload = payment.provider_payload.to_h
        if session.status == "expired" && session.payment_status == "unpaid"
          payload = self.class.closure_payload(payload, session.id)
        end
        url = nil if payload["door_checkout_closed_session_id"] == session.id
        payment.update!(stripe_checkout_session_id: session.id,
          stripe_checkout_url: order.pending? && expires_at.future? ? url : nil,
          provider_payload: payload)
        if url && (order.expired? || order.cancelled?)
          ExpireDoorCheckoutSessionJob.perform_later(payment.id)
        end
      end
    end

    def checkout_lines(order)
      lines = order.order_items.order(:id).map do |item|
        checkout_line([item.name, item.tier_name].compact.join(" · "), item.unit_price_cents, item.quantity, order.currency)
      end
      if order.service_fee_cents.positive?
        lines << checkout_line("HåfaPass service fee", order.service_fee_cents, 1, order.currency)
      end
      lines
    end

    def checkout_line(name, amount, quantity, currency)
      { price_data: { currency: currency, unit_amount: amount, product_data: { name: name.first(120) } }, quantity: quantity }
    end
  end
end

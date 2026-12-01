# frozen_string_literal: true

module Commerce
  class CashSaleCreator
    class Conflict < StandardError; end

    Result = Data.define(:order, :replayed)

    def self.call(**)
      AuditContext.set(fail_open: true) { new(**).call }
    end

    def initialize(event:, user:, parameters:, idempotency_key:)
      @event = event
      @user = user
      @parameters = parameters.to_h.deep_stringify_keys
      @key = idempotency_key.presence
    end

    def call
      raise OrderCreator::CheckoutError, "Idempotency-Key is too long" if key && key.bytesize > 255

      # The receipt, capture, inventory and tickets commit together. A crash
      # cannot leave a completed sale without the identity needed to recover it.
      # Acquire the organization FOR KEY SHARE lock before event locks, matching
      # OrderCreator and EventLifecycle#call, and keep the outer reservation lock
      # compatible with seat-release audit FK checks; a nested weaker lock cannot
      # downgrade FOR UPDATE.
      # For multi-night passes, lock all involved events in ascending ID order.
      Passes::Locking.with_lock_retry do
        Order.transaction do
          CheckoutLock.with_timeout do
            event.organization.lock!("FOR KEY SHARE")
            Passes::Locking.lock_events_for_line_items!(event: event, line_items: parameters["line_items"])
          end
          existing = Order.find_by(cash_sale_key: key) if key
          next replay(existing) if existing

          order = OrderCreator.call(
            event: event,
            user: nil,
            sold_by: user,
            line_items: parameters["line_items"],
            buyer_name: parameters["buyer_name"].presence || "Walk-in",
            buyer_email: parameters["buyer_email"].presence || "walkin-#{SecureRandom.hex(4)}@boxoffice.local",
            buyer_phone: parameters["buyer_phone"],
            seat_hold_token: parameters["seat_hold_token"],
            # Optional for staff; any answers given are validated and kept.
            registration_answers: parameters["registration_answers"],
            payment_required: false,
            service_fee: false,
            source: "box_office",
            payment_method: "door_cash",
            cash_sale_context_locked: true,
            cash_sale_key: key,
            cash_sale_request_digest: key ? request_digest : nil,
            expected_total_cents: parameters["expected_total_cents"]
          ).order
          AuditLogger.record!(action: "box_office.cash_sale_created", auditable: order, event: event,
            actor: user, source: user ? (AuditContext.current.source.presence || "user") : "system", outcome: "succeeded",
            after_data: order.attributes.slice("status", "subtotal_cents", "service_fee_cents", "discount_cents", "total_cents", "payment_method"),
            metadata: { ticket_count: order.tickets.where(parent_ticket_id: nil).count }, deduplication_key: "cash_sale/#{order.id}")
          Result.new(order: order, replayed: false)
        end
      end
    rescue ActiveRecord::RecordNotUnique
      # Different events hold different row locks. The global unique index is
      # the final guard; its losing transaction has already rolled back.
      existing = Order.find_by(cash_sale_key: key) if key
      raise unless existing

      replay(existing)
    end

    private

    attr_reader :event, :user, :parameters, :key

    def replay(order)
      unless order.source == "box_office" && order.payment_method == "door_cash" &&
          order.cash_sale_request_digest == request_digest
        raise Conflict, "Idempotency-Key was already used for a different sale"
      end

      Result.new(order: order, replayed: true)
    end

    def request_digest
      @request_digest ||= begin
        requested = parameters.slice("line_items", "buyer_name", "buyer_email", "buyer_phone", "payment_method", "expected_total_cents",
          "registration_answers")
        requested["seat_hold_digest"] = Digest::SHA256.hexdigest(parameters["seat_hold_token"].to_s)
        identity = { "event_id" => event.id, "organization_id" => event.organization_id, "user_id" => user.id,
                     "request" => requested }
        Digest::SHA256.hexdigest(JSON.generate(canonical(identity)))
      end
    end

    def canonical(value)
      case value
      when Hash then value.keys.sort.to_h { |name| [name, canonical(value[name])] }
      when Array then value.map { |entry| canonical(entry) }
      else value
      end
    end
  end
end

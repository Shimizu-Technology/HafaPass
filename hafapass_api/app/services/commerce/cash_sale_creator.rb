# frozen_string_literal: true

module Commerce
  class CashSaleCreator
    class Conflict < StandardError; end

    Result = Data.define(:order, :replayed, :scan_now_directive) do
      def initialize(order:, replayed:, scan_now_directive: nil)
        super
      end
    end

    DUPLICATE_WAIT_SECONDS = 1
    DUPLICATE_POLL_SECONDS = 0.02

    def self.call(**)
      AuditContext.set(fail_open: true) { new(**).call }
    end

    def initialize(event:, user:, parameters:, idempotency_key:, request: nil)
      @event = event
      @user = user
      @parameters = parameters.to_h.deep_stringify_keys
      @raw_key = idempotency_key.presence
      @key = @raw_key && OfflineCash.normalize_cash_sale_key(@raw_key)
      @request = request
    end

    def call
      raise OrderCreator::CheckoutError, "Idempotency-Key is too long" if key && key.bytesize > 255
      if key && (existing = find_existing_order)
        return replay(existing)
      end
      raise OrderCreator::CheckoutError, "Staff identity is required to sell and admit" if admit_now? && user.nil?

      claim = claim_attempt if key
      return replay(claim.attempt.order) if claim&.attempt&.order_id

      SiteSetting.instance
      admission_event = nil
      result = Passes::Locking.with_lock_retry do
        Order.transaction do
          locked_events = CheckoutLock.with_timeout do
            if claim
              claim.attempt.lock!
              claim.attempt.verify_owner!(claim.lease_token)
            end
            if admit_now?
              # Match docs/LOCKING.md admission prefix before creating/checking in
              # tickets so Ticket#check_in! never upgrades or inverts locks
              # against concurrent scanner syncs:
              # Rank 0 (actor NO KEY UPDATE) -> Rank 1 (org NO KEY UPDATE) -> Rank 2 (event FOR UPDATE).
              user.lock!("FOR NO KEY UPDATE")
              event.organization.lock!("FOR NO KEY UPDATE")
              Passes::Locking.lock_events_for_line_items!(event: event, line_items: parameters["line_items"], admission: true)
            else
              # Acquire the organization FOR KEY SHARE lock before event locks,
              # matching OrderCreator and EventLifecycle#call, and keep the outer
              # reservation lock compatible with seat-release audit FK checks.
              # For multi-night passes, lock all involved events in ascending ID order.
              event.organization.lock!("FOR KEY SHARE")
              Passes::Locking.lock_events_for_line_items!(event: event, line_items: parameters["line_items"])
            end
          end
          existing = find_existing_order if key
          next replay(existing) if existing

          location_entry = event.find_box_office_location(parameters["sales_location"])
          if location_entry.nil?
            raise OrderCreator::CheckoutError, "Unknown sales location for this event."
          end
          resolved_location = location_entry.fetch("name")

          admitted_at = Time.current if admit_now?
          admission_event = validate_admit_now!(location_entry, locked_events, admitted_at) if admit_now?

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
            sales_location: resolved_location,
            cash_sale_key: key,
            cash_sale_request_digest: key ? request_digest : nil,
            expected_total_cents: parameters["expected_total_cents"]
          ).order

          admitted_actions = []
          scan_now_directive = nil
          if admit_now?
            begin
              id_checks = build_id_checks_for_tickets(order, admission_event, admitted_at) if id_check_capable?
              admitted_actions = Admissions::BoxOfficeAdmitter.call(
                order: order, actor: user, request: request, occurred_at: admitted_at,
                event: admission_event, id_checks_by_ticket: id_checks || {}
              )
            rescue Admissions::IdEvidence::VerificationRequired
              scan_now_directive = build_scan_now_directive(order, admission_event, admitted_at)
            rescue Ticket::AdmissionError => e
              raise OrderCreator::CheckoutError, e.message
            end
          end

          AuditLogger.record!(
            action: "box_office.cash_sale_created",
            auditable: order,
            event: event,
            actor: user,
            source: user ? (AuditContext.current.source.presence || "user") : "system",
            outcome: "succeeded",
            after_data: order.attributes.slice("status", "subtotal_cents", "service_fee_cents", "discount_cents", "total_cents", "payment_method"),
            metadata: {
              ticket_count: requested_ticket_count,
              sales_location: order.sales_location,
              admitted_count: admitted_actions.size
            }.compact,
            deduplication_key: "cash_sale/#{order.id}",
            request: request
          )
          claim&.attempt&.reserve!(order)
          Result.new(order: order, replayed: false, scan_now_directive: scan_now_directive)
        end
      end

      Admissions::Counts.expire_headcount_cache!(admission_event) if admission_event && !result.replayed
      result
    rescue OrderCreator::CheckoutError => e
      e.terminal_failure = claim&.attempt&.reject!(claim.lease_token)
      raise
    rescue ActiveRecord::RecordNotUnique
      # Different events hold different row locks. The global unique index is
      # the final guard; its losing transaction has already rolled back.
      existing = find_existing_order if key
      raise unless existing

      replay(existing)
    rescue StandardError
      # This flow has no provider call. A rolled-back reservation can be retried
      # immediately; release! only changes a lease still owned by this request.
      claim&.attempt&.release!(claim.lease_token)
      raise
    end

    private

    attr_reader :event, :user, :parameters, :key, :raw_key, :request

    # UUID-shaped `box-office-` keys are matched case-insensitively within the
    # event (an offline sync stores them lowercase); other keys stay exact.
    def find_existing_order
      matches = OfflineCash.cash_order_matches(key, raw_key, event: event)
      raise Conflict, "Idempotency-Key matches more than one sale" if matches.size > 1

      matches.first
    end

    def claim_attempt
      digest = Digest::SHA256.hexdigest("box-office-cash/#{key}")
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + DUPLICATE_WAIT_SECONDS
      begin
        CheckoutAttempt.claim!(key_digest: digest, request_digest: request_digest)
      rescue CheckoutAttempt::RequestMismatch
        raise Conflict, "Idempotency-Key was already used for a different sale"
      rescue CheckoutAttempt::InProgress
        # The owner may be between claiming the lease and locking the sale.
        # Give it time to finish without holding any journal or event locks.
        CheckoutAttempt.uncached do
          loop do
            remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
            raise unless remaining.positive?

            sleep [remaining, DUPLICATE_POLL_SECONDS].min
            attempt = CheckoutAttempt.find_by(checkout_key_digest: digest)
            break unless attempt&.status_processing? && attempt.lease_expires_at&.future?
          end
        end
        retry
      end
    end

    def admit_now?
      @admit_now ||= ActiveModel::Type::Boolean.new.cast(parameters["admit_now"]) == true
    end

    def validate_admit_now!(location_entry, locked_events, now)
      unless location_entry.fetch("admits_at_door", false) == true
        raise OrderCreator::CheckoutError,
          "Sell and admit now is not enabled for #{location_entry.fetch("name")}. Turn off 'Sell and admit now' to issue tickets for later check-in."
      end

      selected = event.ticket_types.where(id: requested_ticket_type_ids).includes(:ticket_type_included_events).to_a

      # Stored door_check_mode == "verify" always blocks admission, even with id_check_capable.
      if selected.any? { |type| type.door_check_mode == "verify" }
        raise OrderCreator::CheckoutError,
          "Tickets requiring door verification cannot be admitted at the time of sale. Turn off 'Sell and admit now' so the scanner verifies them at entry."
      end

      if selected.any?(&:pass?)
        eligible_ids = selected.map do |type|
          type.pass? ? type.ticket_type_included_events.map(&:included_event_id) : [event.id]
        end.reduce(:&)
        target = locked_events.select do |night|
          eligible_ids.include?(night.id) && Admissions::BoxOfficeAdmitter.eligible_night?(night, actor: user) &&
            night.admit_now_open?(at: now)
        end.min_by { |night| [-night.admit_now_window.fetch(:opens_at).to_i, night.id] }

        if target
          refuse_restricted_without_capability!(selected, target)
          return target
        end

        raise OrderCreator::CheckoutError, I18n.t(:pass_admission_unavailable, scope: :box_office)
      end

      unless event.admit_now_open?(at: now)
        window = event.admit_now_window
        if window && now < window[:opens_at]
          tz = event.event_time_zone
          opens_label = window[:opens_at].in_time_zone(tz).strftime("%b %-d, %Y %-I:%M %p")
          raise OrderCreator::CheckoutError,
            "Sell and admit now opens at #{opens_label} (#{tz.tzinfo.name}). Turn off 'Sell and admit now' to issue tickets for later check-in."
        end

        raise OrderCreator::CheckoutError,
          "Door admission is closed for this event. Turn off 'Sell and admit now' to issue tickets without check-in."
      end

      refuse_restricted_without_capability!(selected, event)
      event
    end

    def id_check_capable?
      @id_check_capable ||= ActiveModel::Type::Boolean.new.cast(parameters["id_check_capable"]) == true
    end

    # Fast-fail when a non-capable client tries to admit restricted types.
    def refuse_restricted_without_capability!(selected, admission_target)
      return if id_check_capable?

      restricted = selected.any? do |type|
        min_age = AgeRestrictions::Resolver.effective_min_age(event: admission_target, ticket_type: type)
        min_age && [18, 21].include?(min_age)
      end
      return unless restricted

      raise OrderCreator::CheckoutError,
        "Tickets requiring door verification cannot be admitted at the time of sale. Turn off 'Sell and admit now' so the scanner verifies them at entry."
    end

    def build_id_checks_for_tickets(order, admission_event, admitted_at)
      submitted_outcome = parameters["id_check_outcome"].to_s
      submitted_count = parameters["id_check_count"].to_i
      scope_entries = Array(parameters["id_check_scope"]).filter_map do |e|
        e = e.stringify_keys if e.respond_to?(:stringify_keys)
        e if e.is_a?(Hash)
      end

      scope_lookup = {}
      scope_entries.each do |entry|
        pair_key = [entry["ticket_type_id"].to_i, (entry["admission_event_id"] || admission_event.id).to_i]
        raise Admissions::IdEvidence::VerificationRequired.new(nil) if scope_lookup.key?(pair_key)
        scope_lookup[pair_key] = entry
      end

      scannable = order.tickets.where(event_id: admission_event.id).includes(:ticket_type).reject(&:pass_parent?)
      restricted_tickets = scannable.select do |ticket|
        Admissions::IdEvidence.scope(ticket, event: admission_event, at: admitted_at)
      end

      raise Admissions::IdEvidence::VerificationRequired.new(nil) unless submitted_count == restricted_tickets.size
      raise Admissions::IdEvidence::VerificationRequired.new(nil) unless submitted_outcome == "ok"

      ticket_checks = {}
      restricted_tickets.each do |ticket|
        scope = Admissions::IdEvidence.scope(ticket, event: admission_event, at: admitted_at)
        pair_key = [ticket.ticket_type_id, admission_event.id]
        entry = scope_lookup[pair_key]

        unless entry && entry["outcome"].to_s == "ok" &&
            entry["min_age"].to_i == scope.fetch("min_age") &&
            entry["rule_version"].to_i == scope.fetch("rule_version") &&
            entry["service_day"].to_s == scope.fetch("service_day")
          raise Admissions::IdEvidence::VerificationRequired.new(scope)
        end

        ticket_checks[ticket.id] = {
          id_check_capable: true,
          id_check_outcome: "ok",
          id_check: scope
        }
      end
      ticket_checks
    end

    def build_scan_now_directive(order, admission_event, at)
      restricted_types = order.order_items.includes(:ticket_type).filter_map do |item|
        type = item.ticket_type
        min_age = AgeRestrictions::Resolver.effective_min_age(event: admission_event, ticket_type: type)
        next unless min_age && [18, 21].include?(min_age)

        { ticket_type_id: type.id, name: type.name, min_age: min_age }
      end

      {
        message: "Scan now · check ID",
        restricted_types: restricted_types,
        admission_event_id: admission_event.id,
        service_day: admission_event.occupancy_day_for(at).iso8601
      }
    end

    def requested_ticket_type_ids
      Array(parameters["line_items"]).filter_map do |item|
        next unless item.is_a?(Hash) || item.respond_to?(:[])

        (item["ticket_type_id"] || item[:ticket_type_id]).to_i
      end.select(&:positive?).uniq
    end

    def requested_ticket_count
      Array(parameters["line_items"]).sum do |item|
        next 0 unless item.is_a?(Hash) || item.respond_to?(:[])

        (item["quantity"] || item[:quantity]).to_i
      end
    end

    def replay(order)
      unless order.source == "box_office" && order.payment_method == "door_cash" &&
          order.cash_sale_request_digest == request_digest
        raise Conflict, "Idempotency-Key was already used for a different sale"
      end

      directive = nil
      if admit_now? && id_check_capable? && order.tickets.none?(&:checked_in?)
        replay_event = order.tickets.scannable.first&.event || event
        directive = build_scan_now_directive(order, replay_event, order.completed_at || Time.current)
        directive = nil unless order.completed? && directive[:restricted_types].any?
      end
      Result.new(order: order, replayed: true, scan_now_directive: directive)
    end

    def request_digest
      @request_digest ||= begin
        requested = parameters.slice("line_items", "buyer_name", "buyer_email", "buyer_phone", "payment_method",
          "expected_total_cents", "registration_answers")
        # Preserve the legacy digest when neither new field is active so a
        # pre-deploy saved sale whose response was lost replays without 409.
        requested["admit_now"] = true if admit_now?
        if id_check_capable?
          requested["id_check_capable"] = true
          requested["id_check_outcome"] = parameters["id_check_outcome"] if parameters["id_check_outcome"].present?
          requested["id_check_count"] = parameters["id_check_count"].to_i if parameters["id_check_count"].present?
          if parameters["id_check_scope"].present?
            canonical = Array(parameters["id_check_scope"]).filter_map do |e|
              e = e.stringify_keys if e.respond_to?(:stringify_keys)
              next unless e.is_a?(Hash)
              e.slice("ticket_type_id", "admission_event_id", "outcome", "min_age", "rule_version", "service_day")
            end.sort_by { |e| [e["ticket_type_id"].to_i, e["admission_event_id"].to_i] }
            requested["id_check_scope_digest"] = Digest::SHA256.hexdigest(canonical.to_json)
          end
        end
        location = parameters["sales_location"].to_s.strip.presence
        requested["sales_location"] = location if location
        requested["seat_hold_digest"] = Digest::SHA256.hexdigest(parameters["seat_hold_token"].to_s)
        identity = { "event_id" => event.id, "organization_id" => event.organization_id, "user_id" => user&.id,
                     "request" => requested }
        CheckoutAttempt.fingerprint(identity)
      end
    end
  end
end

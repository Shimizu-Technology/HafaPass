# frozen_string_literal: true

module Commerce
  module OfflineCash
    class SyncSale
      def self.call(...)
        new(...).call
      end

      def initialize(pack:, key:, parameters:, request: nil)
        @pack = pack
        @event = pack.event
        @seller = pack.seller
        raise WrongDevice unless parameters[:device_id] == pack.device_id

        raw_key = key.to_s
        @request = request
        @quantities = OfflineCash.quantities(parameters[:line_items], maximum: MAX_SALE_QUANTITY)
        @occurred_at = Time.iso8601(parameters[:occurred_at].to_s).utc
        @tendered = Integer(parameters[:tendered_cents].to_s, exception: false)
        @change = Integer(parameters[:change_cents].to_s, exception: false)
        @recover_online = parameters[:recover_online] == true
        unless raw_key.start_with?("box-office-") && DEVICE_ID.match?(raw_key.delete_prefix("box-office-")) &&
            @tendered&.between?(0, MAX_TENDER_CENTS) && @change&.between?(0, @tendered)
          raise Invalid
        end

        # `orders.cash_sale_key` is a case-sensitive unique index, but the UUID
        # is the same device record whatever its spelling. Store and match the
        # lowercase form; `@raw_key` stays only so an order written before this
        # normalization (with a differently cased key) is still found.
        @raw_key = raw_key
        @key = raw_key.downcase
      rescue ArgumentError
        raise Invalid
      end

      def call
        result = OfflineCash.with_door_locks(@event, @seller) do
          @pack.reload
          existing = find_existing_order
          if existing&.offline_cash_details
            raise Conflict unless existing.offline_cash_details["digest"] == digest

            next CashSaleCreator::Result.new(order: existing, replayed: true)
          end
          if existing && changed_since_sale?(existing)
            # Only a committed undo of the whole sale lets the device release
            # its tickets; any other change goes to a manager.
            if whole_sale_undone?(existing)
              raise NeedsAttention.new(changed_since_sale_message(existing), reason: "sale_undone")
            end

            raise NeedsAttention, changed_for_review_message(existing)
          end

          validate_sale_time!
          lines = @pack.lines.group_by { |line| line.fetch("ticket_type_id") }
          types = locked_ticket_types
          total = @quantities.sum do |id, quantity|
            draws = lines.fetch(id) { raise Invalid }
            original = draws.first
            raise Invalid if original["max_per_order"] && quantity > original["max_per_order"]

            quantity * original.fetch("unit_price_cents")
          end
          raise Invalid unless total == @tendered - @change

          validate_online_match!(existing, total) if existing
          allocation_ids = lines.values_at(*@quantities.keys).flatten.pluck("allocation_id")
          allocations = InventoryAllocation.where(id: allocation_ids).order(:id).lock.index_by(&:id)
          coverage = consume_pack!(lines, allocations, original_online_order: existing)
          extensions = existing ? {} : record_type_overflow!(types, coverage)
          # Only a genuinely new journal sale runs through the classifier.
          # An exact online-sale recovery (`existing`) already has the admitted
          # record attached under its own age evidence and must not be re-routed.
          decisions = existing ? [] : classify_lines(types)
          cart_result = Classifier.cart_decision(decisions)
          manager_review = cart_result != :eligible && existing.nil?
          details = { capacity_extensions: extensions, capacity_extended_quantity: extensions.values.sum,
            after_void: @pack.voided_at.present?, after_cancellation: @event.cancelled?, pack_id: @pack.id, digest: digest, tendered_cents: @tendered, change_cents: @change,
            occurred_at: @occurred_at.iso8601(6), over_allotment_quantity: coverage.values.sum(&:last),
            recovered_online: existing.present?,
            pack_version: @pack.pack_version, cart_decision: cart_result.to_s,
            per_line_decisions: decisions.map { |d| { ticket_type_id: d.ticket_type_id, result: d.result.to_s, reason: d.reason } },
            manager_review: manager_review }
          order = if existing
            existing.update!(offline_cash_details: details)
            existing
          else
            record_sale!(types, lines, coverage, details, total, admit: !manager_review)
          end
          audit!(order, details)
          CashSaleCreator::Result.new(order: order, replayed: existing.present?)
        end
        unless result.replayed
          Admissions::Counts.expire_headcount_cache!(@event)
          PublicEventCache.bump_after_commit!
        end
        result
      rescue ActiveRecord::RecordNotUnique
        # The UUID index also fences a collision across events.
        raise Conflict
      end

      private

      # A legacy close (closed_at set, no handoff) rejects late uploads: the
      # cash journal is gone. A handoff seal (handoff_confirmed_at present)
      # permits uploads whose UUID is in the sealed `handoff_journal_entries`,
      # so a provably pre-cutoff sealed record stays recoverable. A manager
      # void does not reject (uploads can still land for reconciliation).
      # Online sales (CashSaleCreator) store the client's key as sent, so a
      # recovery upload may differ from the stored key only by case. Exact
      # spellings use the unique index; the case-insensitive match is scoped
      # to this event (LOWER() cannot use that index). Rows that differ only
      # by case are ambiguous and need a person.
      def find_existing_order
        matches = Order.where(cash_sale_key: [@key, @raw_key].uniq).or(
          @event.orders.where("LOWER(orders.cash_sale_key) = ?", @key)
        ).order(:id).to_a
        raise Conflict if matches.size > 1

        matches.first
      end

      def validate_sale_time!
        if @pack.closed_at && !@pack.voided_at && !sealed_upload?
          raise Invalid
        end
        if @occurred_at < @pack.opens_at.change(usec: (@pack.opens_at.usec / 1000) * 1000) ||
            @occurred_at >= @pack.expires_at || @occurred_at > 30.seconds.from_now
          raise Invalid
        end
      end

      # The upload counts as "sealed" only when the request's UUID AND the
      # per-record digest match a seal entry, AND the sale's `occurred_at` is
      # at or before the handoff confirmation time. Matching UUID alone would
      # let a seller pre-seal a phantom UUID and then upload arbitrary content
      # under that UUID after tightening with the handoff instant as the upper
      # bound (B1 / Sonnet S-A).
      def sealed_upload?
        return false unless @pack.handoff_confirmed?
        return false if @pack.handoff_confirmed_at.present? && @occurred_at > @pack.handoff_confirmed_at

        entries = Array(@pack.handoff_journal_entries)
        return false if entries.empty?

        key_uuid = @key.to_s.delete_prefix("box-office-").downcase
        entry = entries.find { |item| item["uuid"].to_s.downcase == key_uuid }
        return false unless entry

        expected = Commerce::OfflineCash::Handoff.record_digest(
          pack_id: @pack.id, uuid: key_uuid,
          occurred_at: @occurred_at,
          tendered_cents: @tendered, change_cents: @change,
          line_items: @quantities.map { |ticket_type_id, quantity| { ticket_type_id: ticket_type_id, quantity: quantity } }
        )
        ActiveSupport::SecurityUtils.secure_compare(entry["digest"].to_s, expected)
      end

      def locked_ticket_types
        types = @event.ticket_types.where(id: @quantities.keys).order(:id).lock.index_by(&:id)
        raise Invalid unless types.size == @quantities.size

        types
      end

      def digest
        @digest ||= CheckoutAttempt.fingerprint({
          pack_id: @pack.id, quantities: @quantities.sort, occurred_at: @occurred_at.iso8601(6),
          tendered_cents: @tendered, change_cents: @change, recover_online: @recover_online
        }.stringify_keys)
      end

      # The online order this upload recovers was undone or refunded (or an
      # admission was reversed) before the upload arrived. Counting it would
      # consume the pack and report a refunded sale as synced.
      def changed_since_sale?(order)
        !order.completed? || order.refunds.exists? ||
          AuditLog.exists?(action: BoxOfficeSaleVoid::AUDIT_ACTION, deduplication_key: "box_office_void/#{order.id}") ||
          AdmissionAction.kind_reverse.result_accepted.where(ticket_id: order.tickets.select(:id)).exists?
      end

      def whole_sale_undone?(order)
        AuditLog.exists?(action: BoxOfficeSaleVoid::AUDIT_ACTION, deduplication_key: "box_office_void/#{order.id}") &&
          order.tickets.where.not(status: :cancelled).none?
      end

      def changed_since_sale_message(order)
        "Sale #{order.reference} was undone after it was taken, so it was not counted again. " \
          "Its tickets can go back on this device."
      end

      def changed_for_review_message(order)
        "Sale #{order.reference} was refunded or changed after it was taken, so it was not counted. " \
          "A manager needs to review it before any tickets are released."
      end

      def validate_online_match!(order, total)
        unless @recover_online && order.event_id == @event.id && order.sold_by_id == @seller.id &&
            order.source == "box_office" && order.payment_method == "door_cash" &&
            order.sales_location == @pack.sales_location && order.total_cents == total &&
            order.order_items.item_ticket.pluck(:ticket_type_id, :quantity).to_h == @quantities &&
            AdmissionAction.kind_admit.result_accepted.where(ticket_id: order.tickets.select(:id)).count == @quantities.values.sum
          raise Conflict
        end
      end

      def consume_pack!(lines, allocations, original_online_order:)
        # When the pack is already closed or voided, its reservations have
        # been returned to the hold (by Handoff, close! or void!). Decrementing
        # `offline_reserved_quantity` here would double-release. The hold's
        # `remaining_quantity` view is already correct in that case.
        reservations_already_released = @pack.closed_at.present? || @pack.voided_at.present?
        coverage = @quantities.to_h do |id, quantity|
          remaining = quantity
          backed = {}
          lines.fetch(id).each do |line|
            draw = [remaining, line.fetch("remaining")].min
            next if draw.zero?

            remaining -= draw
            line["remaining"] -= draw
            allocation = allocations[line.fetch("allocation_id")]
            next unless allocation

            allocation.decrement!(:offline_reserved_quantity, draw) unless reservations_already_released

            next if original_online_order || allocation.purpose != "box_office" || allocation.sales_location != @pack.sales_location

            remaining_on_hold = reservations_already_released ? allocation.remaining_quantity : allocation.raw_remaining_quantity
            available = [draw, remaining_on_hold].min
            backed[allocation] = available if available.positive?
          end
          raise Invalid unless remaining.zero?

          [id, [backed, original_online_order ? 0 : quantity - backed.values.sum]]
        end
        @pack.update!(lines: @pack.lines)
        coverage
      end

      def record_type_overflow!(types, coverage)
        at = Time.current
        types.each_with_object({}) do |(id, type), extensions|
          _, unbacked = coverage.fetch(id)
          next unless unbacked.positive?

          # A draw converts an existing commitment to sold inventory.
          # Only the unbacked portion can add to committed inventory.
          excess = unbacked - type.uncommitted_sale_quantity(at: at) - type.offline_overflow_quantity
          next unless excess.positive?

          type.increment!(:offline_overflow_quantity, excess, touch: true)
          extensions[id] = excess
        end
      end

      # Classifier bounds for a fresh journal upload:
      #   upper bound = the moment the server PROVES it holds this record.
      #     * For a sale sealed at authenticated handoff, this is
      #       `handoff_confirmed_at` (the sale existed, under the pack's
      #       seal, at that instant — design-p1.md:124).
      #     * For an unsealed upload, it is `Time.current`.
      #   lower bound = the later of the pack's server issue time and its
      #     signed opening instant. For v1 packs with a `preexisting_unknown`
      #     baseline the classifier returns :ambiguous unless historical
      #     evidence has been seeded.
      def classify_lines(types)
        lower_bound = [@pack.opens_at, @pack.created_at].compact.max
        upper_bound = sealed_upload? ? [@pack.handoff_confirmed_at, Time.current].compact.min : Time.current
        types.keys.map do |ticket_type_id|
          result = AgeRuleCutoffs::Classifier.classify(
            admission_event_id: @event.id,
            selling_ticket_type_id: ticket_type_id,
            upper_bound_at: upper_bound,
            lower_bound_at: lower_bound
          )
          Classifier::Decision.new(
            ticket_type_id: ticket_type_id,
            result: result,
            reason: Classifier.reason_for(result)
          )
        end
      end

      def record_sale!(types, lines, coverage, details, total, admit: true)
        age_scope = AgeRestrictions::Resolver.resolve_scope(
          event: @event,
          ticket_types: types.values,
          events_by_id: { @event.id => @event }
        )
        order = Order.create!(event: @event, sold_by: @seller, status: :pending, source: "box_office",
          payment_method: "door_cash", sales_location: @pack.sales_location, cash_sale_key: @key,
          cash_sale_request_digest: digest, offline_cash_details: details, subtotal_cents: total, total_cents: total,
          buyer_name: "Walk-in", buyer_email: "walkin-#{SecureRandom.hex(8)}@boxoffice.local",
          fee_policy_snapshot: @event.fee_policy, buyer_fee_percent_snapshot: @event.buyer_fee_percent,
          processing_fee_bearer_snapshot: "organizer",
          age_acknowledgement_status: age_scope.any? ? "exempt" : nil,
          age_acknowledged_at: nil,
          age_acknowledgement_scope: age_scope)
        expires = 1.minute.from_now
        holds = types.map do |id, type|
          line = lines.fetch(id).first
          quantity = @quantities.fetch(id)
          price = line.fetch("unit_price_cents")
          subtotal = quantity * price
          item = order.order_items.create!(ticket_type: type, item_kind: :ticket, name: line.fetch("name"),
            unit_price_cents: price, quantity: quantity, subtotal_cents: subtotal, organizer_proceeds_cents: subtotal)
          draws, = coverage.fetch(id)
          hold = order.inventory_holds.create!(order_item: item, event: @event, ticket_type: type, quantity: quantity,
            expires_at: expires, allocation_drawn: draws.any?)
          draws.each do |allocation, count|
            hold.inventory_allocation_draws.create!(inventory_allocation: allocation, quantity: count)
          end
          hold
        end
        payment = if total.positive?
          order.payments.create!(provider: "door_cash", provider_payment_id: "door_cash_order_#{order.id}",
            idempotency_key: "door_cash:order:#{order.id}", amount_cents: total, currency: order.currency,
            status: :pending, succeeded_at: @occurred_at, provider_payload: { simulated: !Rails.env.production? })
        end
        result = OrderLifecycle.complete!(order, payment: payment, provider_amount_cents: total,
          provider_currency: order.currency, event_context_locked: true, fresh_ticket_holds: holds,
          offline_cash_at: @occurred_at)
        raise Invalid unless result == :completed

        if admit
          Admissions::BoxOfficeAdmitter.call(order: order, actor: @seller, request: @request,
            occurred_at: @occurred_at, offline_pack: @pack)
        end
        order
      end

      def audit!(order, details)
        AuditLogger.record!(action: "box_office.offline_cash_synced", auditable: order, event: @event,
          organization: @event.organization, actor: @seller, request: @request, outcome: "succeeded",
          metadata: { sales_location: @pack.sales_location, ticket_count: @quantities.values.sum,
            over_allotment_quantity: details.fetch(:over_allotment_quantity),
            capacity_extended_quantity: details.fetch(:capacity_extended_quantity), after_void: details.fetch(:after_void),
            after_cancellation: details.fetch(:after_cancellation) },
          deduplication_key: "offline_cash_sync/#{order.id}")
      end
    end
  end
end

# frozen_string_literal: true

module CheckoutWaitingRooms
  module Admission
    class Required < StandardError; end

    CODE = "waiting_room_required"
    PURPOSE = "checkout-waiting-room"

    module_function

    def required?(event)
      event.checkout_waiting_room_enabled? && !event.live_money_proof_candidate?
    end

    def preflight!(event:, token:, key_digest: nil, request_digest: nil, seat_hold_token: nil, user: nil, line_items: nil, catalog_items: nil)
      return unless required?(event)
      return if donation_only?(event: event, line_items: line_items, catalog_items: catalog_items, seat_hold_token: seat_hold_token)

      room = CheckoutWaitingRoom.find_by(event_id: event.id)
      return if available_entry(room, token)

      if key_digest && request_digest
        return if event.orders.where(checkout_key_digest: key_digest, checkout_request_digest: request_digest)
          .where("checkout_recovery_expires_at > ?", Time.current).exists?

        attempt = CheckoutAttempt.status_processing.find_by(checkout_key_digest: key_digest, request_digest: request_digest)
      end
      return if grace?(room, event: event, attempt: attempt, seat_hold_token: seat_hold_token, user: user,
        line_items: line_items, catalog_items: catalog_items)

      raise Required
    end

    # The caller holds the event lock. Only checkout takes the entry lock and
    # consumes the token. A seat hold reserves seats, but leaves it available.
    def check!(event:, token:, consume: false, attempt: nil, seat_hold_token: nil, user: nil, line_items: nil, catalog_items: nil)
      return unless required?(event)
      return if donation_only?(event: event, line_items: line_items, catalog_items: catalog_items, seat_hold_token: seat_hold_token)

      room = CheckoutWaitingRoom.find_by(event_id: event.id)
      return if grace?(room, event: event, attempt: attempt, seat_hold_token: seat_hold_token, user: user,
        line_items: line_items, catalog_items: catalog_items)

      available_entry(room, token, lock: consume) || raise(Required)
    end

    # Unlimited donation-only checkouts do not draw from ticket capacity or
    # limited merch stock, so they bypass the ticket-on-sale waiting room even
    # when the room is enabled for the event. Unknown or limited-stock items
    # still require admission.
    def donation_only?(event:, line_items:, catalog_items:, seat_hold_token: nil)
      return false if seat_hold_token.present?
      return false if line_items.is_a?(Array) && line_items.any?
      return false unless catalog_items.is_a?(Array) && catalog_items.any?

      ids = catalog_items.filter_map do |item|
        next unless item.is_a?(Hash) || item.is_a?(ActionController::Parameters)

        id = item[:catalog_item_id] || item["catalog_item_id"]
        id.to_i if id.respond_to?(:to_i) && id.to_i.positive?
      end
      return false unless ids.size == catalog_items.size

      items = event.catalog_items.where(active: true, id: ids).to_a
      items.size == ids.uniq.size && items.all? { |item| item.donation? && item.inventory_quantity.nil? }
    end

    def available_entry(room, token, lock: false)
      return unless room && token.is_a?(String) && token.bytesize <= 512 && token.present?

      entry_id, room_id, generation = verifier.verified(token)
      return unless entry_id && room_id == room.id && generation == room.generation

      entries = room.current_entries
      entries = entries.lock("FOR NO KEY UPDATE") if lock
      entry = entries.find_by(id: entry_id)
      entry if entry&.available_admission?
    end

    def token_for(entry)
      verifier.generate([entry.id, entry.checkout_waiting_room_id, entry.generation], expires_at: entry.expires_at)
    end

    def verifier
      Rails.application.message_verifier(PURPOSE)
    end

    def grace?(room, event:, attempt:, seat_hold_token:, user:, line_items:, catalog_items:)
      enabled_at = room&.enabled_at
      now = Time.current
      return false unless enabled_at && now < enabled_at + Commerce::OrderCreator::HOLD_DURATION

      # The canonical request digest includes the event ID and authenticated
      # buyer, so a processing key from another event cannot qualify.
      return true if attempt&.status_processing? && attempt.created_at < enabled_at &&
        attempt.created_at > now - Commerce::OrderCreator::HOLD_DURATION

      return false if catalog_items.present? || !line_items.is_a?(Array) || line_items.empty?

      session = Seating::Credential.find_session(seat_hold_token)
      return false unless session&.status_active? && session.expires_at > now && session.created_at < enabled_at &&
        session.event_seating_configuration.event_id == event.id &&
        (session.user_id.nil? || session.user_id == user&.id)

      requested = Hash.new(0)
      line_items.each do |item|
        return false unless item.is_a?(Hash) || item.is_a?(ActionController::Parameters)

        ticket_type_id = item[:ticket_type_id] || item["ticket_type_id"]
        quantity = item[:quantity] || item["quantity"]
        return false unless ticket_type_id.respond_to?(:to_i) && quantity.respond_to?(:to_i)
        return false unless ticket_type_id.to_i.positive? && quantity.to_i.positive?

        requested[ticket_type_id.to_i] += quantity.to_i
      end
      held = session.seat_holds.status_active.joins(:event_seat).group("event_seats.ticket_type_id").count
      requested == held
    end
  end
end

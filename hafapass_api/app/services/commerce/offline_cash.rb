# frozen_string_literal: true

module Commerce
  module OfflineCash
    class Invalid < StandardError; end
    class Conflict < Invalid; end
    class Forbidden < Invalid; end
    class WrongDevice < Forbidden; end
    # Not retryable: the sale needs a person, so it goes to the device's
    # attention list with this message.
    class NeedsAttention < Invalid
      attr_reader :reason

      def initialize(message = nil, reason: nil)
        @reason = reason
        super(message)
      end
    end

    DEVICE_ID = /\A[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\z/i
    MAX_PACK_QUANTITY = 10_000
    MAX_SALE_QUANTITY = 100
    MAX_TENDER_CENTS = 2_147_483_647

    CASH_SALE_UUID_KEY = /\Abox-office-[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\z/i

    # `box-office-<UUID>` keys name one device record whatever the UUID's
    # spelling, so they are stored and claimed in lowercase on every route
    # (offline sync, online cash sale, recovery). Any other idempotency key is
    # an opaque string and stays exact.
    def self.cash_sale_uuid_key?(key)
      CASH_SALE_UUID_KEY.match?(key.to_s)
    end

    def self.normalize_cash_sale_key(key)
      cash_sale_uuid_key?(key) ? key.to_s.downcase : key
    end

    # Orders recorded under this key: the exact spellings use the unique
    # index (any event, as before); for UUID keys a case-insensitive match
    # scoped to the event also finds rows written before normalization.
    # Callers treat more than one row as a conflict, never a guess.
    def self.cash_order_matches(key, raw_key = key, event:)
      exact = Order.where(cash_sale_key: [key, raw_key].uniq)
      return exact.order(:id).to_a unless cash_sale_uuid_key?(key)

      exact.or(event.orders.where("LOWER(orders.cash_sale_key) = ?", key.to_s.downcase)).order(:id).to_a
    end

    def self.quantities(items, maximum:)
      raise Invalid unless items.is_a?(Array) && items.length.between?(1, maximum)

      items.to_h do |item|
        id = Integer(item[:ticket_type_id].to_s, exception: false)
        quantity = Integer(item[:quantity].to_s, exception: false)
        raise Invalid unless id&.positive? && quantity&.between?(1, maximum)

        [id, quantity]
      end.tap do |result|
        raise Invalid unless result.size == items.size && result.values.sum <= maximum
      end
    end

    def self.with_door_locks(event, seller)
      Passes::Locking.with_lock_retry do
        Order.transaction do
          CheckoutLock.with_timeout do
            seller.lock!("FOR NO KEY UPDATE")
            event.organization.lock!("FOR NO KEY UPDATE")
            event.lock!
          end
          yield
        end
      end
    end

    def self.find_pack(event_id:, seller:, token:)
      signed = OfflineCashPack.verifier.verified(token.to_s, purpose: "offline_cash_pack")
      raise Forbidden unless signed.is_a?(Hash)

      pack = OfflineCashPack.find_by(id: signed["id"], event_id: event_id, seller_id: seller.id)
      raise Forbidden unless pack && signed == pack.signed_snapshot

      pack
    end
  end
end

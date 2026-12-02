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

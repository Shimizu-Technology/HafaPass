# frozen_string_literal: true

module Commerce
  # Money the organizer collects directly, which HåfaPass never holds: door
  # cash, and card sales taken on the organizer's own terminal (order payment
  # method door_card, or a card-present provider payment such as BOH Clover;
  # the organizer's processor settles those to the organizer). It is earned
  # revenue, but never part of the platform payable or a bank transfer.
  module OrganizerCustody
    CASH_METHOD = "door_cash"
    TERMINAL_CARD_METHODS = %w[door_card].freeze
    CASH_KINDS = %w[organizer_retained_cash organizer_cash_return].freeze
    TERMINAL_KINDS = %w[organizer_retained_card organizer_card_return].freeze
    KINDS = (CASH_KINDS + TERMINAL_KINDS).freeze

    # Payment.provider is immutable; a later edit to the order's display
    # method must not turn already-collected money into a payable.
    def self.cash_order_ids(orders, order_ids)
      Set.new(orders.select { |order| order.payment_method == CASH_METHOD }.map(&:id) +
        Payment.where(order_id: order_ids, provider: CASH_METHOD).pluck(:order_id))
    end

    def self.terminal_card_order_ids(orders, order_ids)
      Set.new(orders.select { |order| TERMINAL_CARD_METHODS.include?(order.payment_method) }.map(&:id) +
        Payment.where(order_id: order_ids, provider: CardPresentAccount::PROVIDERS).pluck(:order_id))
    end

    # The same rules as SQL relations, for callers that stay in the database.
    def self.cash_orders(relation)
      relation.where(payment_method: CASH_METHOD).or(relation.where(id: Payment.where(provider: CASH_METHOD).select(:order_id)))
    end

    def self.terminal_card_orders(relation)
      relation.where(payment_method: TERMINAL_CARD_METHODS)
        .or(relation.where(id: Payment.where(provider: CardPresentAccount::PROVIDERS).select(:order_id)))
    end
  end
end

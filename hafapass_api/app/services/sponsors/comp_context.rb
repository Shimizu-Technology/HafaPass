# frozen_string_literal: true

module Sponsors
  # The trusted prelocked input for one sponsor comp order. Only
  # Sponsors::CompIssuer builds it, inside the transaction that already holds
  # the attempt and the package prefix through tiers (docs/LOCKING.md). The
  # context is bound to that transaction, so it cannot be replayed later or
  # passed in from a request.
  class CompContext
    attr_reader :package, :events_by_id, :ticket_types_by_id, :order_key_digest, :request_digest,
      :correction_pass_basis, :correction_pass_child_event_ids

    def self.build(correction: false, correction_pass_basis: nil, correction_pass_child_event_ids: nil, **)
      new(transaction: ApplicationRecord.connection.current_transaction, correction: correction,
        correction_pass_basis: correction_pass_basis,
        correction_pass_child_event_ids: correction_pass_child_event_ids, **)
    end

    def initialize(transaction:, package:, events_by_id:, ticket_types_by_id:, allocations_by_type_id:, tiers_by_type_id:,
      order_key_digest:, request_digest:, correction: false, correction_pass_basis: nil,
      correction_pass_child_event_ids: nil)
      @transaction = transaction
      @package = package
      @events_by_id = events_by_id.dup.freeze
      @ticket_types_by_id = ticket_types_by_id.dup.freeze
      @allocations_by_type_id = allocations_by_type_id.dup.freeze
      @tiers_by_type_id = tiers_by_type_id.dup.freeze
      @order_key_digest = order_key_digest
      @request_digest = request_digest
      @correction = correction
      @correction_pass_basis = correction_pass_basis&.freeze
      @correction_pass_child_event_ids = correction_pass_child_event_ids&.freeze
      freeze
    end
    private_class_method :new

    def current?
      @transaction.open? && @transaction.equal?(ApplicationRecord.connection.current_transaction)
    end

    def locked_event?(event)
      @events_by_id[event.id].equal?(event)
    end

    def ticket_type(id)
      @ticket_types_by_id[id]
    end

    # The package's locked hold for this ticket type. Package lines are unique
    # by type, so a type maps to exactly one allocation.
    def allocation_for(ticket_type)
      allocation = @allocations_by_type_id[ticket_type.id]
      allocation if allocation&.sponsor_package_id == package.id
    end

    def correction?
      @correction
    end

    # Issue-time active public tier price, otherwise the base price. Kept out
    # of the $0 order totals and every settlement, payout and CPA view.
    def face_value_cents(ticket_type)
      @tiers_by_type_id[ticket_type.id]&.price_cents || ticket_type.price_cents
    end
  end
end

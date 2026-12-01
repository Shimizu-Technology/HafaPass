# frozen_string_literal: true

module Passes
  module Transfer
    module_function

    # Order lifecycle locks the same event set before the order. Admission,
    # cancellation and refund writers also serialize on the organization.
    def with_locked_pass(ticket)
      Passes::Locking.with_lock_retry do
        Ticket.transaction do
          ticket.event.organization.lock!("FOR NO KEY UPDATE")
          order = ticket.order
          Passes::Locking.lock_events_for_order!(order)
          order.lock!
          members = order.tickets.where("tickets.id = :id OR tickets.parent_ticket_id = :id", id: ticket.id)
            .order(:id).lock.to_a
          parent = members.find { |member| member.id == ticket.id }
          children = members.reject { |member| member.id == ticket.id }
          ActiveRecord::Associations::Preloader.new(records: children, associations: :event).call
          yield parent, children
        end
      end
    end

    def cutoff(ticket, children)
      child_dates = children.map { |child| [child.event.doors_open_at, child.event.starts_at].compact.min }
      # Includes a purchase-time night that cancelled before issuance and
      # therefore never got a child. Synced bonus nights also count.
      missing_ids = Array(ticket.pass_night_event_ids) - children.map(&:event_id)
      child_dates.concat(Event.where(id: missing_ids).pluck(:doors_open_at, :starts_at).map { |times| times.compact.min })
      child_dates.compact.min
    end

    def block_reason(ticket, children: ticket.child_tickets, at: Time.current)
      return :unavailable unless ticket.issued? && ticket.event.transfers_available? &&
        !ticket.inventory_retained? && !ticket.refund_pending? &&
        !ticket.order.ticket_access_blocked? && ticket.order.ticket_fulfilled?
      return :cap if ticket.ticket_transfers.count(&:accepted?) >= ticket.ticket_type.pass_transfer_cap
      return :unavailable unless children.any? { |child| child.issued? && child.event.eligible_pass_night? }

      closes_at = cutoff(ticket, children)
      return :cutoff unless closes_at && closes_at > at
      return :cutoff if children.any? { |child| child.checked_in? || child.first_admitted_at.present? }
      return :cutoff if AdmissionAction.where(ticket_id: children.map(&:id)).kind_admit.result_accepted.exists?

      nil
    end
  end
end

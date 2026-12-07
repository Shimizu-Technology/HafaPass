# frozen_string_literal: true

require "digest"

module Commerce
  # "Undo last sale" at the box office. A seller voids their own most recent
  # door cash sale for this event within WINDOW of selling it, for example
  # after choosing the wrong ticket type or count. Anything else (an older
  # sale, someone else's sale, a ticket scanned again, any refund) goes to a
  # Owner or Finance login through the normal refund flow.
  #
  # The void reuses the existing machinery instead of deleting anything:
  # the sale's immediate admissions are reversed with append-only admission
  # actions, then the whole order is returned through RefundCreator's cash
  # return (or FreeTicketCancellation for a $0 sale). Inventory, named-hold
  # draws, the drawer report, settlements and the audit trail follow the
  # same rules as any organizer cash refund.
  #
  # The seller's box office access is rechecked under the locks: once their
  # event assignment is removed, expires (their shift has ended), or is
  # changed or re-created in any way after the sale, only a manager can
  # return the sale. Owners, organization managers and admins without an
  # event assignment keep the plain own-sale rule. Sales with offline-cash
  # evidence (PR #283) also go to a manager.
  #
  # Lock order (docs/LOCKING.md): actor (rank 0, FOR NO KEY UPDATE) →
  # organization (rank 1, FOR NO KEY UPDATE) → event (rank 2) → order
  # (rank 3) → tickets by ID (rank 3a). RefundCreator and
  # FreeTicketCancellation then re-enter the same rows (harmless) and go on
  # to ticket types (rank 5) inside this one transaction.
  class BoxOfficeSaleVoid
    class Refused < StandardError; end

    WINDOW = 5.minutes
    REASON = "box_office_sale_voided"
    REVERSAL_REASON = "box_office_sale_voided"
    AUDIT_ACTION = "box_office.cash_sale_voided"

    Result = Data.define(:order, :replayed, :returned_cents, :recorded_at, :recorded_by)

    def self.call(**)
      new(**).call
    end

    # The seller's latest cash sale for the event and whether it can still be
    # undone. Read without locks for the box office screen; `call` decides.
    # With order_id, that sale of the seller's instead, so a cashier whose
    # undo response was lost can check what happened to it.
    def self.candidate(event:, user:, order_id: nil, at: Time.current)
      order = if order_id
        seller_cash_sales(event, user).find_by(id: order_id)
      else
        latest_cash_sale(event, user)
      end
      return unless order

      service = new(event: event, user: user, order_id: order.id)
      reason = service.send(:unavailable_reason, order, at: at)
      reason ||= service.send(:ticket_unavailable_reason,
        order.tickets.includes(:ticket_type, :inventory_retention, :admission_actions).order(:id).to_a)
      { order: order, undo_until: order.completed_at && (order.completed_at + WINDOW), unavailable_reason: reason,
        void: service.send(:void_record, order) }
    end

    def self.seller_cash_sales(event, user)
      event.orders.where(source: "box_office", payment_method: "door_cash", sold_by_id: user.id).where.not(completed_at: nil)
    end

    def self.latest_cash_sale(event, user)
      seller_cash_sales(event, user).order(completed_at: :desc, id: :desc).first
    end

    # Hook for PR #283 (offline cash): an order synced from an offline pack,
    # or an online sale recovered after an offline timeout, carries
    # offline_cash_details. Detected defensively so this works before and
    # after that column exists.
    def self.offline_cash?(order)
      order.has_attribute?(:offline_cash_details) && order[:offline_cash_details].present?
    end

    def initialize(event:, user:, order_id:, request: nil)
      @event = event
      @user = user
      @order_id = order_id.to_i
      @request = request
    end

    def call
      raise Refused, "Staff identity is required to undo a sale" unless user

      result = Order.transaction do
        CheckoutLock.with_timeout do
          user.lock!("FOR NO KEY UPDATE")
          event.organization.lock!("FOR NO KEY UPDATE")
          event.lock!
        end
        # Team changes take the same organization and event locks, so this
        # sees any removal that committed while this request waited.
        unless OrganizationAuthorization.allowed?(user: user, organization: event.organization, permission: :box_office,
            event: event)
          raise Refused, "Your box office access for this event has ended. Ask an Owner or Finance user to use Refunds."
        end
        order = event.orders.lock.find_by(id: order_id)
        raise Refused, "This sale was not found for this event." unless order
        unless order.source == "box_office" && order.payment_method == "door_cash" && order.sold_by_id == user.id
          raise Refused, "You can only undo your own cash sales."
        end
        next replay_result(order) if voided?(order)

        reason = unavailable_reason(order, at: Time.current)
        raise Refused, reason if reason

        tickets = order.tickets.includes(:ticket_type, :inventory_retention, :admission_actions).order(:id).lock.to_a
        tickets.each { |ticket| ticket.association(:event).target = event if ticket.event_id == event.id }
        reason = ticket_unavailable_reason(tickets)
        raise Refused, reason if reason

        reversed = reverse_box_office_admissions!(order, tickets)
        refund = return_sale!(order, tickets)
        AuditLogger.record!(
          action: AUDIT_ACTION,
          auditable: order,
          event: event,
          actor: user,
          outcome: "succeeded",
          before_data: { status: "completed", amount_cents: order.total_cents, currency: order.currency },
          after_data: order.reload.attributes.slice("status", "total_cents", "refund_amount_cents", "payment_method"),
          metadata: {
            ticket_count: tickets.count { |ticket| ticket.parent_ticket_id.nil? },
            sales_location: order.sales_location,
            reversed_admission_count: reversed,
            refund_id: refund&.id
          }.compact,
          deduplication_key: audit_key(order),
          request: request
        )
        replay_result(order, replayed: false)
      end
      Admissions::Counts.expire_headcount_cache!(event) unless result.replayed
      result
    rescue RefundCreator::RefundError => e
      raise Refused, e.message
    end

    private

    attr_reader :event, :user, :order_id, :request

    def audit_key(order)
      "box_office_void/#{order.id}"
    end

    def voided?(order)
      AuditLog.where(action: AUDIT_ACTION, deduplication_key: audit_key(order)).exists?
    end

    # What the committed void recorded: the cash returned, when, and by whom.
    def void_record(order)
      audit = AuditLog.find_by(action: AUDIT_ACTION, deduplication_key: audit_key(order))
      return unless audit

      refund_id = audit.metadata.to_h["refund_id"]
      {
        returned_cents: refund_id ? order.refunds.where(id: refund_id).sum(:amount_cents) : 0,
        recorded_at: audit.occurred_at,
        recorded_by: BoxOfficeReceipt.seller_display_name(audit.actor_user) || "Unassigned"
      }
    end

    def replay_result(order, replayed: true)
      record = void_record(order) || {}
      Result.new(order: order, replayed: replayed, returned_cents: record[:returned_cents].to_i,
        recorded_at: record[:recorded_at], recorded_by: record[:recorded_by])
    end

    def unavailable_reason(order, at:)
      return "This sale was already undone." if voided?(order)
      pass_tickets = order.tickets.where(ticket_type_id: TicketType.where(is_pass: true).select(:id))
      if pass_tickets.or(order.tickets.where.not(parent_ticket_id: nil)).exists?
        return I18n.t(:undo_pass_unavailable, scope: :box_office)
      end
      if self.class.offline_cash?(order)
        return "This sale was recorded offline, so it can't be undone here. Ask an Owner or Finance user to use Refunds."
      end
      unless order.completed? && order.refunds.none?
        return "This sale has a refund or another change. Ask an Owner or Finance user to use Refunds."
      end
      if order.completed_at.nil? || order.completed_at < at - WINDOW
        return "Undo is available for 5 minutes after a sale. Ask an Owner or Finance user to use Refunds."
      end
      if assignment_changed_since?(order)
        return "Your event assignment changed after this sale. Ask an Owner or Finance user to use Refunds."
      end
      if shift_ended_since?(order)
        return "You ended your shift at this location after this sale. Ask an Owner or Finance user to use Refunds."
      end
      if self.class.latest_cash_sale(event, user)&.id != order.id
        return "Only your most recent cash sale can be undone. Ask an Owner or Finance user to use Refunds."
      end
      return "This sale needs review. Ask an Owner or Finance user to use Refunds." if order.ticket_access_blocked?

      nil
    end

    # Any assignment row for this seller and event created or updated after
    # the sale (a role change, re-creation, revocation or new expiry) is a
    # new shift. Assignment rows are written only when they change.
    def assignment_changed_since?(order)
      EventStaffAssignment.where(event_id: event.id, user_id: user.id)
        .where("created_at > :at OR updated_at > :at", at: order.completed_at).exists?
    end

    # Ending an offline cash shift (closing or voiding the seller's pack at
    # this location) hands the drawer over; earlier sales go to a manager.
    def shift_ended_since?(order)
      OfflineCashPack.where(event_id: event.id, seller_id: user.id, sales_location: order.sales_location)
        .where("closed_at > ?", order.completed_at).exists?
    end

    # Every admission on the sale's tickets must be the sale's own
    # sell-and-admit, so a ticket scanned again (or reversed, or exited)
    # since the sale is never voided here.
    def ticket_unavailable_reason(tickets)
      tickets.each do |ticket|
        return "A ticket from this sale has changed. Ask an Owner or Finance user to use Refunds." if
          ticket.cancelled? || ticket.transferred? || ticket.holder_user_id.present? || ticket.inventory_retained?

        others = ticket.admission_actions.reject { |action| sale_admission?(action) }
        return "A ticket from this sale has been scanned since. Ask an Owner or Finance user to use Refunds." if others.any?
        return "A ticket from this sale has been scanned since. Ask an Owner or Finance user to use Refunds." if
          ticket.checked_in? && ticket.admission_actions.none? { |action| sale_admission?(action) }
        return "A ticket from this sale has been scanned since. Ask an Owner or Finance user to use Refunds." if
          ticket.re_entry_count.to_i.positive? || ticket.last_exit_at.present?
      end
      nil
    end

    def sale_admission?(action)
      action.kind_admit? && action.result_accepted? && action.source_manual? && action.scanner_device_id.nil? &&
        action.actor_user_id == user.id && action.metadata.to_h["box_office"] == true
    end

    def reverse_box_office_admissions!(order, tickets)
      now = Time.current
      tickets.select(&:checked_in?).sum do |ticket|
        admission = ticket.admission_actions.find { |action| sale_admission?(action) }
        ticket.reverse_check_in!
        action = AdmissionAction.create!(
          organization: event.organization,
          event: ticket.event,
          ticket: ticket,
          scanner_device: nil,
          actor_user: user,
          reverses_action: admission,
          action_uuid: SecureRandom.uuid,
          kind: :reverse,
          source: :manual,
          result: :accepted,
          reason_code: REVERSAL_REASON,
          credential_hash: admission.credential_hash,
          occurred_at: now,
          received_at: now,
          occupancy_day: admission.occupancy_day,
          attendee_snapshot: admission.attendee_snapshot,
          metadata: { box_office: true, order_id: order.id, sales_location: order.sales_location }.compact
        )
        AuditLogger.record!(
          action: "ticket.check_in_reversed",
          auditable: action,
          actor: user,
          organization: event.organization,
          event: ticket.event,
          after_data: { result: action.result, reason_code: action.reason_code, ticket_id: ticket.id },
          metadata: { event_id: ticket.event_id },
          request: request,
          deduplication_key: "ticket_check_in_reversed/#{ticket.id}/#{action.id}"
        )
        1
      end
    end

    def return_sale!(order, tickets)
      key = "box-office-void:order:#{order.id}"
      if order.total_cents.zero?
        FreeTicketCancellation.call(order: order, tickets: tickets.select { |ticket| ticket.parent_ticket_id.nil? },
          actor: user, reason: REASON, idempotency_key: key, voided_sale: true)
        return nil
      end

      refund = RefundCreator.call(
        order: order,
        reason: REASON,
        requested_by: user,
        idempotency_key: key,
        organizer_initiated: true,
        cash_return: { reference: "Undo of #{order.reference}", returned_at: Time.current.utc.iso8601(6) }
      )
      raise Refused, "The sale could not be undone. Ask an Owner or Finance user to use Refunds." unless refund.succeeded?

      refund
    end
  end
end

# frozen_string_literal: true

require "digest"

module Admissions
  # Atomically admits all scannable single-night tickets on a box-office order
  # under the seller's identity and existing check-in/audit/headcount paths.
  #
  # Lock contract (docs/LOCKING.md): caller must already hold Rank 0 (actor
  # FOR NO KEY UPDATE) -> Rank 1 (organization FOR NO KEY UPDATE) -> Rank 2
  # (event FOR UPDATE) in an open transaction before invoking this service so
  # Ticket#check_in!'s ticket entry prefix never upgrades or inverts locks.
  class BoxOfficeAdmitter
    def self.call(**)
      new(**).call
    end

    def initialize(order:, actor:, request: nil, occurred_at: Time.current)
      @order = order
      @event = order.event
      @actor = actor
      @request = request
      @occurred_at = occurred_at
    end

    def call
      raise Ticket::AdmissionError, "Staff identity is required for admission" unless @actor

      all_tickets = @order.tickets.includes(:ticket_type).order(:id).to_a
      if all_tickets.any? { |ticket| ticket.pass_parent? || ticket.pass_child? }
        raise Ticket::AdmissionError, "Multi-night passes cannot be admitted at the time of sale."
      end

      scannable = all_tickets.reject(&:pass_parent?)
      raise Ticket::AdmissionError, "No admissible tickets were issued for this order." if scannable.empty?

      gate_name = @order.sales_location.presence || @event.default_box_office_location
      scan_day = @event.occupancy_day_for(@occurred_at)

      actions = scannable.map do |ticket|
        ticket.check_in!(actor: @actor, occurred_at: @occurred_at)

        action = AdmissionAction.create!(
          organization: @event.organization,
          event: @event,
          ticket: ticket,
          scanner_device: nil,
          actor_user: @actor,
          action_uuid: SecureRandom.uuid,
          kind: :admit,
          source: :manual,
          result: :accepted,
          reason_code: "admitted",
          credential_hash: Digest::SHA256.hexdigest(ticket.scan_credential),
          occurred_at: @occurred_at,
          received_at: @occurred_at,
          occupancy_day: scan_day,
          attendee_snapshot: {
            code: "HP-T#{ticket.id}",
            attendee_name: ticket.attendee_name,
            ticket_type: ticket.ticket_type&.name
          }.compact,
          metadata: {
            box_office: true,
            gate_name: gate_name,
            sales_location: @order.sales_location
          }.compact
        )

        AuditLogger.record!(
          action: "ticket.checked_in",
          auditable: action,
          actor: @actor,
          organization: @event.organization,
          event: @event,
          after_data: { result: action.result, reason_code: action.reason_code, ticket_id: ticket.id },
          metadata: { event_id: @event.id },
          request: @request,
          deduplication_key: "ticket_check_in/#{ticket.id}/#{action.id}"
        )

        action
      end

      Admissions::Counts.expire_headcount_cache!(@event)
      actions
    end
  end
end

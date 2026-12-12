# frozen_string_literal: true

require "digest"

module Admissions
  # Atomically admits the order’s scannable tickets for the selected night
  # under the seller's identity and existing check-in/audit/headcount paths.
  #
  # Lock contract (docs/LOCKING.md): caller must already hold Rank 0 (actor
  # FOR NO KEY UPDATE) -> Rank 1 (organization FOR NO KEY UPDATE) -> Rank 2
  # (selling event and any included nights FOR UPDATE, in ID order) before
  # invoking this service in an open transaction so
  # Ticket#check_in!'s ticket entry prefix never upgrades or inverts locks.
  class BoxOfficeAdmitter
    def self.call(**)
      new(**).call
    end

    def self.eligible_night?(event, actor:)
      event.published? && OrganizationAuthorization.allowed?(user: actor, organization: event.organization,
        permission: :scan, event: event)
    end

    def initialize(order:, actor:, request: nil, occurred_at: Time.current, offline_pack: nil, event: order.event, id_checks_by_ticket: {})
      @order = order
      @event = event
      @actor = actor
      @request = request
      @offline_pack = offline_pack
      @occurred_at = occurred_at
      @id_checks_by_ticket = id_checks_by_ticket
    end

    def call
      raise Ticket::AdmissionError, "Staff identity is required for admission" unless @actor
      unless @offline_pack
        unless OrganizationAuthorization.allowed?(user: @actor, organization: @event.organization,
            permission: :scan, event: @event)
          raise Ticket::AdmissionError, "Scanner assignment is no longer active"
        end
        raise Ticket::AdmissionError, "Event is #{@event.status}; check-in is unavailable" unless @event.published?
      end

      @order.lock!
      scannable = @order.tickets.where(event_id: @event.id).includes(:ticket_type, :inventory_retention)
        .order(:id).lock.to_a.reject(&:pass_parent?)
      scannable.each { |ticket| ticket.association(:event).target = @event }
      raise Ticket::AdmissionError, "No admissible tickets were issued for this order." if scannable.empty?

      if !@offline_pack && scannable.any? { |ticket| ticket.ticket_type&.door_check_mode == "verify" }
        raise Ticket::AdmissionError,
          "Tickets requiring door verification cannot be admitted at the time of sale."
      end
      if scannable.any? { |ticket| !ticket.issued? }
        raise Ticket::AdmissionError, "Ticket is not in issued status"
      end

      checked_evidence = {}
      if @offline_pack
        # An offline pack is only issued for all-ages effective eligibility,
        # so no ID evidence was collected at the till. If the event has since
        # been tightened (the sale is provably pre-cutoff / :eligible), stamp
        # `id_check_not_recorded` on the admission action so night summaries
        # and audit queries can distinguish this from an unchecked live sale
        # (design-p1.md:102, consistent with Admissions::Reconciler).
        scannable.each do |ticket|
          scope = IdEvidence.scope(ticket, event: @event, at: @occurred_at)
          next unless scope

          checked_evidence[ticket.id] = IdEvidence.attributes("id_check_not_recorded").except(:credential_hash)
        end
      else
        validate_signed_waivers!
        scannable.each do |ticket|
          evidence = @id_checks_by_ticket.fetch(ticket.id, {})
          scope = IdEvidence.scope(ticket, event: @event, at: @occurred_at)
          if scope && !IdEvidence.typed?(evidence)
            raise Ticket::AdmissionError,
              "Tickets requiring door verification cannot be admitted at the time of sale. Turn off 'Sell and admit now' so the scanner verifies them at entry."
          end
          checked_evidence[ticket.id] = IdEvidence.require_ok!(evidence, scope).except(:credential_hash)
        end
      end

      gate_name = @order.sales_location.presence || @event.default_box_office_location
      scan_day = @event.occupancy_day_for(@occurred_at)

      scannable.map do |ticket|
        ticket.check_in!(actor: @actor, occurred_at: @occurred_at, context_locked: true, skip_wallet_sync: true)

        action = AdmissionAction.create!(
          **checked_evidence.fetch(ticket.id, {}),
          organization: @event.organization,
          event: @event,
          ticket: ticket,
          scanner_device: nil,
          actor_user: @actor,
          action_uuid: SecureRandom.uuid,
          kind: :admit,
          source: @offline_pack ? :offline : :manual,
          result: :accepted,
          reason_code: "admitted",
          credential_hash: Digest::SHA256.hexdigest(ticket.scan_credential),
          occurred_at: @occurred_at,
          received_at: @offline_pack ? Time.current : @occurred_at,
          occupancy_day: scan_day,
          attendee_snapshot: {
            code: "HP-T#{ticket.id}",
            attendee_name: ticket.attendee_name,
            ticket_type: ticket.ticket_type&.name
          }.compact,
          metadata: {
            box_office: true,
            offline_pack_id: @offline_pack&.id,
            gate_name: gate_name,
            sales_location: @order.sales_location,
            submitted_id_evidence: IdEvidence.fingerprint(@id_checks_by_ticket.fetch(ticket.id, {}))
          }.compact
        )

        @event.increment!(:admission_manifest_generation) if action.id_check_outcome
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
    end

    private

    def validate_signed_waivers!
      issued = @order.tickets.issued.includes(:ticket_type, parent_ticket: :ticket_type).to_a
      waivers = EventWaiver.published.where(required: true, event_id: issued.map(&:event_id).uniq).to_a.group_by(&:event_id)
      return if waivers.empty?

      if issued.any? { |ticket| !Waivers::TicketStatus.for(ticket, required_waivers_by_event: waivers, include_active_link: false).waiver_signed? }
        raise Ticket::AdmissionError, I18n.t(:admit_now_waiver_required, scope: :box_office)
      end
    end
  end
end

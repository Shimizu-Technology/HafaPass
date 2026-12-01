# frozen_string_literal: true

module Waivers
  class TicketStatus
    Result = Data.define(:waiver_required, :waiver_signed, :status, :acceptances, :pending_waivers, :active_link) do
      alias_method :waiver_required?, :waiver_required
      alias_method :waiver_signed?, :waiver_signed
    end

    def self.for(ticket, required_waivers: nil)
      new(ticket, required_waivers: required_waivers).call
    end

    def initialize(ticket, required_waivers: nil)
      @ticket = ticket
      @required_waivers = required_waivers
    end

    def call
      applicable = applicable_required_waivers
      if applicable.empty?
        return Result.new(
          waiver_required: false,
          waiver_signed: true,
          status: "not_required",
          acceptances: current_acceptances,
          pending_waivers: [],
          active_link: nil
        )
      end

      matched = []
      pending = []
      applicable.each do |waiver|
        acceptance = acceptance_for(waiver)
        if acceptance
          matched << acceptance
        else
          pending << waiver
        end
      end

      if pending.empty?
        status = matched.any?(&:guardian_signed?) ? "guardian_signed" : "signed"
        Result.new(
          waiver_required: true,
          waiver_signed: true,
          status: status,
          acceptances: matched,
          pending_waivers: [],
          active_link: nil
        )
      else
        Result.new(
          waiver_required: true,
          waiver_signed: false,
          status: "pending",
          acceptances: matched,
          pending_waivers: pending,
          active_link: current_active_link
        )
      end
    end

    private

    attr_reader :ticket

    def effective_ticket
      @effective_ticket ||= ticket.pass_child? && ticket.parent_ticket ? ticket.parent_ticket : ticket
    end

    def applicable_required_waivers
      waivers = if @required_waivers
        @required_waivers
      else
        source_event = effective_ticket.event
        if source_event.association(:event_waivers).loaded?
          source_event.event_waivers.select { |w| w.active? && w.required? }.sort_by(&:id)
        else
          source_event.event_waivers.published.where(required: true).to_a
        end
      end
      waivers.select { |w| w.applies_to_ticket_type?(effective_ticket.ticket_type_id) }
    end

    def current_acceptances
      @current_acceptances ||= begin
        target = effective_ticket
        ticket_rows = if target.association(:waiver_acceptances).loaded?
          target.waiver_acceptances.select { |a| a.holder_generation == target.waiver_generation }
        else
          target.waiver_acceptances.where(holder_generation: target.waiver_generation).to_a
        end

        legacy_rows = if target.waiver_generation == 0
          if target.order.association(:waiver_acceptances).loaded?
            target.order.waiver_acceptances.select { |a| a.ticket_id.nil? }
          else
            target.order.waiver_acceptances.where(ticket_id: nil).to_a
          end
        else
          []
        end

        ticket_rows + legacy_rows
      end
    end

    def acceptance_for(waiver)
      # Prefer an explicit per-ticket acceptance over a legacy order-level acceptance.
      current_acceptances.find { |a| a.event_waiver_id == waiver.id && a.ticket_id.present? } ||
        current_acceptances.find { |a| a.event_waiver_id == waiver.id && a.ticket_id.nil? }
    end

    def current_active_link
      target = effective_ticket
      now = Time.current
      links = if target.association(:waiver_signing_links).loaded?
        target.waiver_signing_links
      else
        target.waiver_signing_links.to_a
      end
      links.select { |link| link.holder_generation == target.waiver_generation && link.active?(at: now) }.max_by(&:id)
    end
  end
end

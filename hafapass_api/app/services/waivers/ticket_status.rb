# frozen_string_literal: true

module Waivers
  # Single canonical waiver resolver for status, manifest, online reconciler,
  # sign-later links, reminders, and organizer views.
  #
  # Pass rule: one person holds a pass, so they sign once on the parent pass
  # ticket and that covers every included night. For a pass night child ticket,
  # the required waivers are the night event's required waivers plus the pass
  # event's required waivers (if any), satisfied by acceptances recorded on the
  # parent ticket matching each waiver's current version.
  class TicketStatus
    Result = Data.define(:waiver_required, :waiver_signed, :status, :acceptances, :pending_waivers, :active_link) do
      alias_method :waiver_required?, :waiver_required
      alias_method :waiver_signed?, :waiver_signed
    end

    class << self
      def for(ticket, required_waivers: nil, required_waivers_by_event: nil, include_active_link: false)
        new(
          ticket,
          required_waivers: required_waivers,
          required_waivers_by_event: required_waivers_by_event,
          include_active_link: include_active_link
        ).call
      end

      def signing_ticket_for(ticket)
        ticket.pass_child? && ticket.parent_ticket ? ticket.parent_ticket : ticket
      end

      # One SQL query that loads published required waivers for an event AND any
      # pass event whose pass ticket types include this event.
      def required_waivers_by_event_for_event(event)
        event_id = event.is_a?(Event) ? event.id : event.to_i
        EventWaiver.published.where(required: true)
          .where(
            "event_waivers.event_id = :event_id OR event_waivers.event_id IN (" \
            "SELECT DISTINCT ticket_types.event_id FROM ticket_types " \
            "INNER JOIN ticket_type_included_events ON ticket_type_included_events.ticket_type_id = ticket_types.id " \
            "WHERE ticket_type_included_events.included_event_id = :event_id)",
            event_id: event_id
          )
          .order(:id)
          .to_a
          .group_by(&:event_id)
      end

      # All published active waivers (required and optional) that can be signed
      # on `ticket` (resolving pass children to their parent pass ticket, and
      # including waivers from all included night events for pass parents).
      def applicable_waivers_for(ticket)
        target = signing_ticket_for(ticket)
        event_ids = event_ids_for_signing_ticket(target)
        EventWaiver.published.where(event_id: event_ids).order(:id).to_a
          .select { |waiver| waiver.applies_to_ticket_type?(target.ticket_type_id) }
          .uniq(&:id)
      end

      def event_ids_for_signing_ticket(ticket)
        target = signing_ticket_for(ticket)
        ids = [target.event_id]
        if target.pass_parent?
          child_event_ids = if target.association(:child_tickets).loaded?
            target.child_tickets.reject(&:cancelled?).map(&:event_id)
          else
            target.child_tickets.where.not(status: :cancelled).distinct.pluck(:event_id)
          end
          if child_event_ids.empty?
            child_event_ids = target.ticket_type.ticket_type_included_events.pluck(:included_event_id)
          end
          ids.concat(child_event_ids)
        end
        ids.compact.uniq
      end
    end

    def initialize(ticket, required_waivers: nil, required_waivers_by_event: nil, include_active_link: false)
      @ticket = ticket
      @required_waivers = required_waivers
      @required_waivers_by_event = required_waivers_by_event
      @include_active_link = include_active_link
    end

    def call
      applicable = applicable_required_waivers
      if applicable.empty?
        return Result.new(
          waiver_required: false,
          waiver_signed: true,
          status: "not_required",
          acceptances: [],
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
          active_link: @include_active_link ? current_active_link : nil
        )
      end
    end

    private

    attr_reader :ticket

    def signing_ticket
      @signing_ticket ||= self.class.signing_ticket_for(ticket)
    end

    def applicable_required_waivers
      waivers = if !@required_waivers_by_event.nil?
        waivers_from_event_map(@required_waivers_by_event)
      elsif !@required_waivers.nil?
        @required_waivers
      else
        load_required_waivers
      end
      waivers.select { |w| w.applies_to_ticket_type?(signing_ticket.ticket_type_id) }.uniq(&:id)
    end

    def waivers_from_event_map(map)
      if ticket.pass_child? && ticket.parent_ticket
        list = Array(map[ticket.event_id]) + Array(map[ticket.parent_ticket.event_id])
        list.uniq(&:id).sort_by(&:id)
      elsif ticket.pass_parent?
        event_ids = self.class.event_ids_for_signing_ticket(ticket)
        event_ids.flat_map { |eid| Array(map[eid]) }.uniq(&:id).sort_by(&:id)
      else
        Array(map[ticket.event_id])
      end
    end

    def load_required_waivers
      if ticket.pass_child? && ticket.parent_ticket
        event_ids = [ticket.event_id, ticket.parent_ticket.event_id].compact.uniq
        if ticket.association(:event).loaded? && ticket.event.association(:event_waivers).loaded? &&
            ticket.parent_ticket.association(:event).loaded? && ticket.parent_ticket.event.association(:event_waivers).loaded?
          (ticket.event.event_waivers.to_a + ticket.parent_ticket.event.event_waivers.to_a)
            .select { |w| w.active? && w.required? }.uniq(&:id).sort_by(&:id)
        else
          EventWaiver.published.where(required: true, event_id: event_ids).order(:id).to_a
        end
      elsif ticket.pass_parent?
        event_ids = self.class.event_ids_for_signing_ticket(ticket)
        EventWaiver.published.where(required: true, event_id: event_ids).order(:id).to_a
      else
        source_event = ticket.event
        if source_event.association(:event_waivers).loaded?
          source_event.event_waivers.select { |w| w.active? && w.required? }.sort_by(&:id)
        else
          source_event.event_waivers.published.where(required: true).order(:id).to_a
        end
      end
    end

    def current_acceptances
      @current_acceptances ||= begin
        target = signing_ticket
        ticket_rows = if target.association(:waiver_acceptances).loaded?
          target.waiver_acceptances.select { |a| a.holder_generation == target.waiver_generation }
        else
          target.waiver_acceptances.where(holder_generation: target.waiver_generation).to_a
        end

        legacy_rows = if target.waiver_generation == 0
          # A pass child shares the same order as its parent pass ticket; reuse
          # ticket.order when already preloaded to avoid an extra SELECT.
          target_order = if target.order_id == ticket.order_id && ticket.association(:order).loaded?
            ticket.order
          else
            target.order
          end
          if target_order.association(:waiver_acceptances).loaded?
            target_order.waiver_acceptances.select { |a| a.ticket_id.nil? }
          else
            target_order.waiver_acceptances.where(ticket_id: nil).to_a
          end
        else
          []
        end

        ticket_rows + legacy_rows
      end
    end

    def acceptance_for(waiver)
      # Prefer an explicit per-ticket acceptance over a legacy order-level acceptance,
      # matching the waiver's current version.
      current_acceptances.find { |a| a.event_waiver_id == waiver.id && a.version == waiver.version && a.ticket_id.present? } ||
        current_acceptances.find { |a| a.event_waiver_id == waiver.id && a.version == waiver.version && a.ticket_id.nil? }
    end

    def current_active_link
      target = signing_ticket
      now = Time.current
      links = if target.association(:waiver_signing_links).loaded?
        target.waiver_signing_links
      else
        target.waiver_signing_links.where(holder_generation: target.waiver_generation, used_at: nil, revoked_at: nil).to_a
      end
      links.select { |l| l.holder_generation == target.waiver_generation && l.active?(at: now) }.max_by(&:id)
    end
  end
end

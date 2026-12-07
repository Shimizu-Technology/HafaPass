# frozen_string_literal: true

module Sponsors
  class PackageReport
    attr_reader :package

    def initialize(package)
      @package = package
    end

    def call
      lines = package.lines.includes(:event, :ticket_type, inventory_allocation: :guest_list_entries).order(:id)
      allocations = lines.map(&:inventory_allocation)
      allocation_ids = allocations.map(&:id)

      root_tickets = load_root_tickets(allocation_ids)
      claim_counts = load_claim_counts(allocation_ids)
      night_admissions = load_night_admissions(allocation_ids, root_tickets)

      night_event_ids = night_admissions.values.flat_map(&:keys).uniq
      @night_events = Event.where(id: night_event_ids).index_by(&:id)

      lines.map do |line|
        alloc = line.inventory_allocation
        roots = root_tickets.fetch(alloc.id, [])
        build_line(line, alloc, roots, claim_counts.fetch(alloc.id, 0), night_admissions.fetch(alloc.id, {}))
      end
    end

    private

    def load_root_tickets(allocation_ids)
      Ticket.where(inventory_allocation_id: allocation_ids, parent_ticket_id: nil)
        .includes(:child_tickets, :order)
        .group_by(&:inventory_allocation_id)
    end

    def load_claim_counts(allocation_ids)
      Ticket.joins(:order)
        .where(inventory_allocation_id: allocation_ids, parent_ticket_id: nil)
        .where.not(orders: { sponsor_claim_id: nil })
        .group(:inventory_allocation_id).count
    end

    def load_night_admissions(allocation_ids, root_tickets_by_alloc)
      scannable_map = {}

      root_tickets_by_alloc.each do |alloc_id, roots|
        roots.each do |root|
          next if root.cancelled?

          if root.child_tickets.loaded? ? root.child_tickets.any? : root.pass_parent?
            children = root.child_tickets.loaded? ? root.child_tickets : root.child_tickets.to_a
            children.each do |child|
              next if child.cancelled?
              (scannable_map[[alloc_id, child.event_id]] ||= []) << child.id
            end
          else
            (scannable_map[[alloc_id, root.event_id]] ||= []) << root.id
          end
        end
      end

      return {} if scannable_map.empty?

      all_ticket_ids = scannable_map.values.flatten.uniq
      checked_in_set = load_checked_in_tickets(all_ticket_ids)

      result = Hash.new { |h, k| h[k] = {} }
      scannable_map.each do |(alloc_id, event_id), ticket_ids|
        scannable_count = ticket_ids.size
        checked_in_count = ticket_ids.count { |tid| checked_in_set.include?([tid, event_id]) }
        result[alloc_id][event_id] = {
          scannable_count: scannable_count,
          checked_in: checked_in_count,
          no_show: scannable_count - checked_in_count
        }
      end
      result
    end

    def load_checked_in_tickets(ticket_ids)
      return Set.new if ticket_ids.empty?

      rows = AdmissionAction
        .where(ticket_id: ticket_ids, kind: :admit, result: :accepted)
        .where(
          "NOT EXISTS (SELECT 1 FROM admission_actions rev " \
          "WHERE rev.reverses_action_id = admission_actions.id AND rev.result = 0)"
        )
        .distinct
        .pluck(:ticket_id, :event_id)

      rows.to_set
    end

    def build_line(line, alloc, roots, claimed, nights)
      active_roots = roots.reject(&:cancelled?)
      returned = roots.count { |r| r.cancelled? && r.cancellation_reason != "comp_corrected" }

      event_map = {}
      nights.each do |event_id, counts|
        event = @night_events[event_id]
        event_map[event_id] = {
          event_id: event_id,
          event_name: event&.title || "Unknown",
          scannable_count: counts[:scannable_count],
          checked_in: counts[:checked_in],
          no_show: counts[:no_show]
        }
      end

      {
        allocation_id: alloc.id,
        event_id: line.event_id,
        event_name: line.event.title,
        ticket_type_id: line.ticket_type_id,
        ticket_type_name: line.ticket_type.name,
        per_type_cap: line.per_type_cap,
        held: alloc.quantity,
        assigned: alloc.guest_list_entries.sum(&:quantity),
        claimed: claimed,
        gross_issued: alloc.issued_quantity + alloc.corrected_quantity,
        corrections: alloc.corrected_quantity,
        returned: returned,
        net_issued: alloc.issued_quantity - returned,
        unclaimed: alloc.remaining_quantity,
        released: alloc.released_quantity,
        face_value_cents: active_roots.sum { |t| t.face_value_cents.to_i },
        nights: event_map.values
      }
    end
  end
end

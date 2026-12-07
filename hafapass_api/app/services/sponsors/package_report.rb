# frozen_string_literal: true

module Sponsors
  class PackageReport
    ACTIVE_STATUSES = %w[issued checked_in].freeze

    attr_reader :package

    def initialize(package)
      @package = package
    end

    def call
      lines = package.lines.includes(:event, :ticket_type, inventory_allocation: :guest_list_entries).order(:id)
      allocation_ids = lines.map(&:inventory_allocation_id)

      root_tickets = load_root_tickets(allocation_ids)
      claim_counts = load_claim_counts(allocation_ids)
      pending_draws = load_pending_draws(allocation_ids)
      night_admissions = load_night_admissions(allocation_ids, root_tickets)

      night_event_ids = night_admissions.values.flat_map(&:keys).uniq
      @night_events = Event.where(id: night_event_ids).index_by(&:id)

      lines.map do |line|
        alloc = line.inventory_allocation
        roots = root_tickets.fetch(alloc.id, [])
        build_line(line, alloc, roots, claim_counts.fetch(alloc.id, 0),
          pending_draws.fetch(alloc.id, 0), night_admissions.fetch(alloc.id, {}))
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

    def load_pending_draws(allocation_ids)
      InventoryAllocationDraw.joins(:inventory_hold)
        .where(inventory_allocation_id: allocation_ids)
        .merge(InventoryHold.active.where("inventory_holds.expires_at > ?", Time.current))
        .group(:inventory_allocation_id).sum(:quantity)
    end

    def load_night_admissions(allocation_ids, root_tickets_by_alloc)
      scannable_map = {}

      root_tickets_by_alloc.each do |alloc_id, roots|
        roots.each do |root|
          next unless active_ticket?(root)

          if root.child_tickets.loaded? ? root.child_tickets.any? : root.pass_parent?
            children = root.child_tickets.loaded? ? root.child_tickets : root.child_tickets.to_a
            children.each do |child|
              next unless active_ticket?(child)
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
        .where(ticket_id: ticket_ids, result: :accepted)
        .where(
          "(kind = :admit OR (kind = :override AND reason_code = 'lead_override_admitted'))",
          admit: AdmissionAction.kinds[:admit], override: AdmissionAction.kinds[:override]
        )
        .where(
          "NOT EXISTS (SELECT 1 FROM admission_actions rev " \
          "WHERE rev.reverses_action_id = admission_actions.id AND rev.result = 0)"
        )
        .distinct
        .pluck(:ticket_id, :event_id)

      rows.to_set
    end

    def build_line(line, alloc, roots, claimed, pending, nights)
      active_roots = roots.select { |r| active_ticket?(r) }
      returned = roots.count { |r| r.cancelled? && r.cancellation_reason != "comp_corrected" }

      # Unredeemed guest assignments and pending checkout draws reduce unclaimed
      # stock because they represent reserved-but-not-yet-issued capacity. Redeemed
      # entries are already counted in issued_quantity by the allocation counters.
      unredeemed_guests = alloc.guest_list_entries.select { |e| !e.redeemed? }.sum(&:quantity)
      unclaimed = [alloc.quantity - alloc.issued_quantity - alloc.released_quantity -
        pending - unredeemed_guests - alloc.offline_reserved_quantity, 0].max

      sorted_nights = nights.sort_by { |eid, _| [(@night_events[eid]&.starts_at || Time.at(0)), eid] }
        .map do |event_id, counts|
          event = @night_events[event_id]
          {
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
        unclaimed: unclaimed,
        released: alloc.released_quantity,
        face_value_cents: active_roots.sum { |t| t.face_value_cents.to_i },
        nights: sorted_nights
      }
    end

    def active_ticket?(ticket)
      !ticket.cancelled? && !ticket.transferred?
    end

    class << self
      def batch_recipients(allocation_ids)
        Ticket.joins(:order)
          .where(inventory_allocation_id: allocation_ids, parent_ticket_id: nil, status: ACTIVE_STATUSES)
          .where(orders: { source: Order::COMP_SOURCES })
          .includes(:order).order(:id)
          .group_by(&:inventory_allocation_id)
          .transform_values do |tickets|
            tickets.map do |t|
              source = t.order.sponsor_claim_id? ? "claim" : "named_comp"
              { name: t.attendee_name.presence || t.order.buyer_name,
                email: t.attendee_email.presence || t.order.buyer_email,
                ticket_id: t.id, source: source }
            end
          end
      end

      def build_totals(lines)
        totals = REPORT_SUM_FIELDS.index_with { 0 }
        all_nights = {}
        lines.each do |line|
          REPORT_SUM_FIELDS.each { |f| totals[f] += line[f].to_i }
          (line[:nights] || []).each do |night|
            eid = night[:event_id]
            entry = (all_nights[eid] ||= { event_id: eid, event_name: night[:event_name], scannable_count: 0, checked_in: 0, no_show: 0 })
            entry[:scannable_count] += night[:scannable_count]
            entry[:checked_in] += night[:checked_in]
            entry[:no_show] += night[:no_show]
          end
        end
        night_events = Event.where(id: all_nights.keys).index_by(&:id)
        totals[:nights] = all_nights.values.sort_by { |n| [(night_events[n[:event_id]]&.starts_at || Time.at(0)), n[:event_id]] }
        totals
      end
    end

    REPORT_SUM_FIELDS = %i[held assigned claimed gross_issued corrections returned net_issued unclaimed released face_value_cents].freeze
  end
end

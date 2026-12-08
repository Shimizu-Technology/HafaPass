# frozen_string_literal: true

module Commerce
  module OfflineCash
    class PackManager
      MAX_PACK_AGE = 48.hours

      def self.issue!(event:, seller:, device_id:, location:, line_items:)
        raise Invalid unless DEVICE_ID.match?(device_id.to_s)

        quantities = OfflineCash.quantities(line_items, maximum: MAX_PACK_QUANTITY)
        OfflineCash.with_door_locks(event, seller) do
          permissions = OrganizationAuthorization.permissions_for(user: seller, organization: event.organization, event: event)
          raise Forbidden unless permissions[:box_office] && permissions[:scan]

          now = Time.current
          window = event.admit_now_window
          location_entry = event.find_box_office_location(location)
          unless event.published? && !event.live_money_proof_candidate? && !event.assigned_seating? &&
              location_entry&.fetch("admits_at_door", false) && window && window[:closes_at] > now &&
              window[:opens_at] < now + MAX_PACK_AGE && event.sales_open?(at: [now, window[:opens_at]].max)
            raise Invalid
          end

          name = location_entry.fetch("name")
          existing = OfflineCashPack.open.find_by(event: event, seller: seller, device_id: device_id)
          if existing
            raise Conflict unless existing.sales_location == name && existing.expires_at > now
            next existing
          end

          opens_at = [now, window[:opens_at]].max
          lines = reserve!(event, name, quantities, at: opens_at)
          pack = OfflineCashPack.create!(event: event, seller: seller, device_id: device_id, sales_location: name,
            opens_at: opens_at, expires_at: [window[:closes_at], now + MAX_PACK_AGE].min, lines: lines,
            pack_version: OfflineCashPack::CURRENT_PACK_VERSION)
          audit!(pack, "box_office.offline_pack_issued", quantities.values.sum)
          pack
        end
      end

      def self.close!(pack)
        OfflineCash.with_door_locks(pack.event, pack.seller) do
          pack.reload
          next if pack.closed_at

          remaining = release_reservations!(pack)
          pack.update!(closed_at: Time.current)
          audit!(pack, "box_office.offline_pack_closed", remaining)
        end
      end

      def self.void!(pack, manager:, reason:)
        reason = reason.to_s.strip
        raise Invalid unless reason.length.between?(1, 500)

        OfflineCash.with_door_locks(pack.event, manager) do
          unless OrganizationAuthorization.allowed?(user: manager, organization: pack.event.organization,
              event: pack.event, permission: :manage_inventory)
            raise Forbidden
          end

          pack.reload
          next if pack.voided_at
          raise Conflict if pack.closed_at

          remaining = release_reservations!(pack)
          now = Time.current
          pack.update!(closed_at: now, voided_at: now)
          AuditLogger.record!(action: "box_office.offline_pack_voided", auditable: pack, event: pack.event,
            actor: manager, metadata: { ticket_count: remaining, sales_location: pack.sales_location, void_reason: reason },
            deduplication_key: "offline_cash_pack_voided/#{pack.id}")
        end
      end

      def self.release_reservations!(pack)
        lines = pack.lines.select { |line| line.fetch("remaining").positive? }
        pack.event.ticket_types.where(id: lines.pluck("ticket_type_id")).order(:id).lock.load
        allocations = InventoryAllocation.where(id: lines.pluck("allocation_id")).order(:id).lock.index_by(&:id)
        lines.sum do |line|
          count = line.fetch("remaining")
          allocations.fetch(line.fetch("allocation_id")).decrement!(:offline_reserved_quantity, count)
          count
        end
      end
      private_class_method :release_reservations!

      def self.reserve!(event, location, quantities, at:)
        types = event.ticket_types.where(id: quantities.keys).order(:id).lock.to_a
        raise Invalid unless types.size == quantities.size

        rule_version = event.age_rule_version

        holds = event.inventory_allocations.box_office.where(sales_location: location, ticket_type_id: quantities.keys)
          .order(:id).lock.to_a.group_by(&:ticket_type_id)
        types.flat_map do |type|
          remaining = quantities.fetch(type.id)
          # Centralise the effective rule through AgeRestrictions::Resolver so a
          # per-type override (p1.08) is respected automatically. The resolver
          # returns nil for all-ages; coerce to 0 for the signed snapshot.
          effective_min = AgeRestrictions::Resolver.effective_min_age(event: event, ticket_type: type).to_i

          # A fixed-price pack owns general admission inventory. Quantity-priced
          # tiers need their own reservations, and verification cannot run here.
          # p1.07 restricts offline cash lines to all-ages effective eligibility
          # and leaves verify/pass/seated types to the online path.
          unless !type.pass? && !type.roster_reserved? && type.door_check_mode != "verify" && type.on_sale?(at: at) &&
              !type.event_seats.exists? && !type.pricing_tiers.exists? && effective_min.zero? &&
              (type.door_allocation.nil? || remaining <= type.door_cap_remaining)
            raise Invalid
          end

          lines = holds.fetch(type.id, []).filter_map do |hold|
            next if hold.roster_reserved?

            draw = [hold.remaining_quantity, remaining].min
            next if draw.zero?

            hold.increment!(:offline_reserved_quantity, draw)
            remaining -= draw
            { ticket_type_id: type.id, name: type.name, unit_price_cents: type.price_cents,
              allocation_id: hold.id, quantity: draw, remaining: draw, max_per_order: type.max_per_order,
              min_age: effective_min, rule_version: rule_version }
          end
          raise Invalid unless remaining.zero?

          lines
        end
      end
      private_class_method :reserve!

      def self.audit!(pack, action, count)
        AuditLogger.record!(action: action, auditable: pack, event: pack.event,
          organization: pack.event.organization, actor: pack.seller, outcome: "succeeded",
          metadata: { ticket_count: count, sales_location: pack.sales_location },
          deduplication_key: "#{action}/#{pack.id}")
      end
      private_class_method :audit!
    end
  end
end

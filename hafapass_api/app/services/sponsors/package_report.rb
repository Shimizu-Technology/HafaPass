# frozen_string_literal: true

module Sponsors
  class PackageReport
    class Forbidden < StandardError; end

    ACTIVE_STATUSES = %w[issued checked_in].freeze
    SINGLE_PACKAGE_JSON_FIELDS = %i[
      id sponsor_id name state claim_deadline_at event_id event_series_id closed_at
    ].freeze
    ROLLUP_PACKAGE_JSON_FIELDS = %i[
      id name state claim_deadline_at event_id event_series_id
    ].freeze
    REPORT_SUM_FIELDS = %i[
      held assigned claimed gross_issued corrections returned net_issued unclaimed released face_value_cents
    ].freeze

    class << self
      def call(package, organization: nil, user: nil, permitted_recipient_event_ids: nil, include_recipients: true)
        package_id = package.is_a?(SponsorPackage) ? package.id : package
        explicit_permitted_ids = normalize_event_ids(permitted_recipient_event_ids)

        with_consistent_snapshot do
          scope = organization ? organization.sponsor_packages : SponsorPackage
          snapshot_package = scope.includes(:sponsor).find_by(id: package_id)
          raise ActiveRecord::RecordNotFound, "SponsorPackage #{package_id} not found" unless snapshot_package

          org = organization || (snapshot_package.organization if user)
          permitted_ids = if user && org
            authorize_single_package!(snapshot_package, organization: org, user: user)
          else
            explicit_permitted_ids
          end

          built = new(
            packages: [snapshot_package],
            permitted_recipient_event_ids: permitted_ids,
            include_recipients: include_recipients,
            package_json_fields: SINGLE_PACKAGE_JSON_FIELDS
          ).build

          package_entry = built.fetch(:packages).first
          lines = package_entry&.fetch(:lines) || []
          {
            package: package_entry.fetch(:package),
            sponsor: snapshot_package.sponsor.as_json(only: %i[id name]),
            lines: lines,
            totals: built.fetch(:totals),
            has_unreconciled_lines: built.fetch(:has_unreconciled_lines),
            # Compatibility aggregate: true only when lines exist and every line permits
            # recipient viewing; the Organizer UI gates each line via line[:can_view_recipients].
            can_view_recipients: lines.any? && lines.all? { |line| line[:can_view_recipients] }
          }
        end
      end

      def for_sponsor(target, organization: nil, user: nil, permitted_recipient_event_ids: nil, include_recipients: false)
        permitted_ids = normalize_event_ids(permitted_recipient_event_ids)

        if sponsor_lookup_target?(target, organization)
          build_for_sponsor_lookup(
            target,
            organization: organization,
            user: user,
            permitted_ids: permitted_ids,
            include_recipients: include_recipients
          )
        else
          build_for_package_list(
            target,
            permitted_ids: permitted_ids,
            include_recipients: include_recipients
          )
        end
      end

      def batch_recipients(allocation_ids)
        return {} if allocation_ids.empty?

        Ticket.joins(:order)
          .joins("INNER JOIN sponsor_package_lines ON sponsor_package_lines.inventory_allocation_id = tickets.inventory_allocation_id")
          .joins("LEFT OUTER JOIN sponsor_claims ON sponsor_claims.id = orders.sponsor_claim_id")
          .where(inventory_allocation_id: allocation_ids, parent_ticket_id: nil, status: ACTIVE_STATUSES)
          .where("tickets.created_at >= sponsor_package_lines.created_at")
          .where(
            "NOT EXISTS (" \
            "SELECT 1 FROM guest_list_entries gle " \
            "WHERE gle.order_id = tickets.order_id " \
            "AND gle.inventory_allocation_id = tickets.inventory_allocation_id " \
            "AND gle.created_at < sponsor_package_lines.created_at" \
            ")"
          )
          .where(orders: { source: Order::COMP_SOURCES })
          .where("orders.sponsor_claim_id IS NULL OR sponsor_claims.status = :completed",
            completed: SponsorClaim.statuses[:completed])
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

      def build_totals(lines, night_events: nil)
        totals = REPORT_SUM_FIELDS.index_with { 0 }
        all_nights = {}
        lines.each do |line|
          REPORT_SUM_FIELDS.each { |f| totals[f] += line[f].to_i }
          (line[:nights] || []).each do |night|
            eid = night[:event_id]
            entry = (all_nights[eid] ||= {
              event_id: eid, event_name: night[:event_name], scannable_count: 0, checked_in: 0, no_show: 0
            })
            entry[:scannable_count] += night[:scannable_count]
            entry[:checked_in] += night[:checked_in]
            entry[:no_show] += night[:no_show]
          end
        end
        events_by_id = if all_nights.empty?
          {}
        elsif night_events
          night_events
        else
          Event.where(id: all_nights.keys).index_by(&:id)
        end
        totals[:nights] = all_nights.values.sort_by do |n|
          [(events_by_id[n[:event_id]]&.starts_at || Time.at(0)), n[:event_id]]
        end
        totals
      end

      private

      def sponsor_lookup_target?(target, organization)
        target.is_a?(Sponsor) || (organization.present? && (target.is_a?(Integer) || target.is_a?(String)))
      end

      def build_for_sponsor_lookup(target, organization:, user:, permitted_ids:, include_recipients:)
        org = organization || target.organization
        sponsor_id = target.is_a?(Sponsor) ? target.id : target

        with_consistent_snapshot do
          snapshot_sponsor = org.sponsors.find(sponsor_id)
          all_packages = load_sponsor_packages(org, snapshot_sponsor)
          authorized_packages = user ? filter_authorized_packages(all_packages, organization: org, user: user) : all_packages

          built = if authorized_packages.empty?
            { packages: [], totals: build_totals([]), has_unreconciled_lines: false }
          else
            new(
              packages: authorized_packages,
              permitted_recipient_event_ids: permitted_ids,
              include_recipients: include_recipients,
              package_json_fields: ROLLUP_PACKAGE_JSON_FIELDS
            ).build
          end

          total_count = all_packages.size
          included_count = authorized_packages.size
          omitted_count = total_count - included_count

          built.merge(
            sponsor: snapshot_sponsor.as_json(only: %i[id name]),
            total_packages_count: total_count,
            included_packages_count: included_count,
            omitted_packages_count: omitted_count,
            partial: omitted_count.positive?
          )
        end
      end

      def build_for_package_list(target, permitted_ids:, include_recipients:)
        package_list = Array(target)
        if package_list.empty?
          return { packages: [], totals: build_totals([]), has_unreconciled_lines: false }
        end

        package_ids = package_list.map(&:id)
        with_consistent_snapshot do
          by_id = SponsorPackage.where(id: package_ids).index_by(&:id)
          snapshot_packages = package_ids.filter_map { |id| by_id[id] }
          if snapshot_packages.empty?
            next { packages: [], totals: build_totals([]), has_unreconciled_lines: false }
          end

          new(
            packages: snapshot_packages,
            permitted_recipient_event_ids: permitted_ids,
            include_recipients: include_recipients,
            package_json_fields: ROLLUP_PACKAGE_JSON_FIELDS
          ).build
        end
      end

      def load_sponsor_packages(organization, sponsor)
        organization.sponsor_packages.where(sponsor_id: sponsor.id).order(:name, :id).to_a
      end

      def authorize_single_package!(package, organization:, user:)
        unless OrganizationAuthorization.allowed?(user: user, organization: organization, permission: :manage_inventory)
          raise Forbidden, "You do not have permission to perform this action"
        end

        selling = snapshot_selling_events(package, organization: organization)
        perms_by_event_id = selling.empty? ? {} : OrganizationAuthorization.permissions_for_events(
          user: user, organization: organization, events: selling
        )
        unless selling.all? { |evt| perms_by_event_id.dig(evt.id, :manage_inventory) }
          raise Forbidden, "You do not have permission to perform this action"
        end

        selling.select { |evt| perms_by_event_id.dig(evt.id, :view_attendees) }.map(&:id).to_set
      end

      def snapshot_selling_events(package, organization:)
        if package.event_id
          organization.events.where(id: package.event_id).to_a
        elsif package.event_series_id
          event_ids = EventSeriesMembership.where(event_series_id: package.event_series_id).pluck(:event_id)
          event_ids.empty? ? [] : organization.events.where(id: event_ids).to_a
        else
          []
        end
      end

      def filter_authorized_packages(packages, organization:, user:)
        return [] if packages.empty?

        direct_event_ids = packages.filter_map(&:event_id).uniq
        series_ids = packages.filter_map(&:event_series_id).uniq
        series_event_ids_by_series = if series_ids.empty?
          {}
        else
          EventSeriesMembership.where(event_series_id: series_ids)
            .pluck(:event_series_id, :event_id)
            .group_by(&:first)
            .transform_values { |rows| rows.map(&:last) }
        end

        all_event_ids = (direct_event_ids + series_event_ids_by_series.values.flatten).uniq
        events_by_id = all_event_ids.empty? ? {} : organization.events.where(id: all_event_ids).index_by(&:id)
        perms_by_event_id = events_by_id.empty? ? {} : OrganizationAuthorization.permissions_for_events(
          user: user, organization: organization, events: events_by_id.values
        )

        packages.select do |pkg|
          selling_ids = pkg.event_id ? [pkg.event_id] : series_event_ids_by_series.fetch(pkg.event_series_id, [])
          selling = selling_ids.filter_map { |eid| events_by_id[eid] }
          selling.all? { |evt| perms_by_event_id.dig(evt.id, :manage_inventory) }
        end
      end

      def with_consistent_snapshot
        conn = ActiveRecord::Base.connection
        if conn.open_transactions.zero?
          ActiveRecord::Base.transaction(isolation: :repeatable_read) do
            conn.execute("SET TRANSACTION READ ONLY")
            yield
          end
        else
          yield
        end
      end

      def normalize_event_ids(event_ids)
        return nil if event_ids.nil?

        event_ids.map(&:to_i).to_set
      end
    end

    def initialize(package = nil, packages: nil, permitted_recipient_event_ids: nil, include_recipients: false,
      package_json_fields: ROLLUP_PACKAGE_JSON_FIELDS)
      @packages = packages || Array(package)
      @permitted_recipient_event_ids = permitted_recipient_event_ids
      @include_recipients = include_recipients
      @package_json_fields = package_json_fields
    end

    def call
      self.class.call(
        @packages.first,
        permitted_recipient_event_ids: @permitted_recipient_event_ids,
        include_recipients: @include_recipients
      ).fetch(:lines)
    end

    def build
      package_ids = @packages.map(&:id)
      lines = load_package_lines(package_ids)
      allocation_ids = lines.map(&:inventory_allocation_id)

      guest_totals = load_guest_entry_totals(allocation_ids)
      root_tickets = load_root_tickets(allocation_ids)
      claim_counts = load_claim_counts(allocation_ids)
      pending_draws = load_pending_draws(allocation_ids)
      corrected_old_ticket_ids, pre_link_correction_alloc_ids = load_comp_corrections(allocation_ids)
      pre_link_ticket_alloc_ids = load_pre_link_ticket_alloc_ids(allocation_ids)
      night_admissions = load_night_admissions(root_tickets)

      night_event_ids = night_admissions.values.flat_map(&:keys).uniq.sort
      @night_events = night_event_ids.empty? ? {} : Event.where(id: night_event_ids).index_by(&:id)

      permitted_alloc_ids = if @include_recipients
        lines.select { |line| recipient_view_permitted?(line.event_id) }.map(&:inventory_allocation_id)
      else
        []
      end
      recipients_by_alloc = permitted_alloc_ids.empty? ? {} : self.class.batch_recipients(permitted_alloc_ids)

      built_by_package = Hash.new { |h, k| h[k] = [] }
      all_built_lines = []

      lines.each do |line|
        alloc = line.inventory_allocation
        roots = root_tickets.fetch(alloc.id, [])
        guests = guest_totals.fetch(alloc.id, { assigned: 0, unredeemed: 0, has_pre_link: false })
        unreconciled = pre_link_ticket_alloc_ids.include?(alloc.id) ||
          guests[:has_pre_link] ||
          pre_link_correction_alloc_ids.include?(alloc.id)
        can_view = @include_recipients && recipient_view_permitted?(line.event_id)
        built = build_line(
          line, alloc, roots, guests,
          claim_counts.fetch(alloc.id, 0),
          pending_draws.fetch(alloc.id, 0),
          corrected_old_ticket_ids,
          night_admissions.fetch(alloc.id, {}),
          unreconciled_pre_link_activity: unreconciled,
          can_view_recipients: can_view,
          recipients: can_view ? recipients_by_alloc.fetch(alloc.id, []) : nil
        )
        built_by_package[line.sponsor_package_id] << built
        all_built_lines << built
      end

      package_reports = @packages.map do |pkg|
        {
          package: pkg.as_json(only: @package_json_fields),
          lines: built_by_package[pkg.id]
        }
      end

      {
        packages: package_reports,
        totals: self.class.build_totals(all_built_lines, night_events: @night_events),
        has_unreconciled_lines: all_built_lines.any? { |line| line[:unreconciled_pre_link_activity] }
      }
    end

    private

    def recipient_view_permitted?(event_id)
      return false if @permitted_recipient_event_ids.nil?

      @permitted_recipient_event_ids.include?(event_id)
    end

    def load_package_lines(package_ids)
      return [] if package_ids.empty?

      SponsorPackageLine.where(sponsor_package_id: package_ids)
        .includes(:event, :ticket_type, :inventory_allocation)
        .order(:id)
        .to_a
    end

    def load_guest_entry_totals(allocation_ids)
      return {} if allocation_ids.empty?

      GuestListEntry
        .joins("INNER JOIN sponsor_package_lines ON sponsor_package_lines.inventory_allocation_id = guest_list_entries.inventory_allocation_id")
        .where(inventory_allocation_id: allocation_ids)
        .group(:inventory_allocation_id)
        .pluck(
          :inventory_allocation_id,
          Arel.sql("COALESCE(SUM(quantity), 0)"),
          Arel.sql("COALESCE(SUM(CASE WHEN NOT redeemed THEN quantity ELSE 0 END), 0)"),
          Arel.sql("BOOL_OR(guest_list_entries.created_at < sponsor_package_lines.created_at)")
        )
        .to_h do |alloc_id, assigned, unredeemed, has_pre_link|
          [alloc_id, { assigned: assigned.to_i, unredeemed: unredeemed.to_i, has_pre_link: has_pre_link == true }]
        end
    end

    def load_root_tickets(allocation_ids)
      return {} if allocation_ids.empty?

      Ticket.joins(:order)
        .joins("LEFT OUTER JOIN sponsor_claims ON sponsor_claims.id = orders.sponsor_claim_id")
        .where(inventory_allocation_id: allocation_ids, parent_ticket_id: nil)
        .where("orders.sponsor_claim_id IS NULL OR sponsor_claims.status = :completed",
          completed: SponsorClaim.statuses[:completed])
        .select(:id, :inventory_allocation_id, :event_id, :ticket_type_id, :parent_ticket_id, :status, :face_value_cents)
        .includes(:ticket_type)
        .order(:id)
        .group_by(&:inventory_allocation_id)
    end

    def load_pre_link_ticket_alloc_ids(allocation_ids)
      return Set.new if allocation_ids.empty?

      Ticket
        .joins("INNER JOIN sponsor_package_lines ON sponsor_package_lines.inventory_allocation_id = tickets.inventory_allocation_id")
        .where(inventory_allocation_id: allocation_ids, parent_ticket_id: nil)
        .where("tickets.created_at < sponsor_package_lines.created_at")
        .distinct
        .pluck(:inventory_allocation_id)
        .to_set
    end

    def load_claim_counts(allocation_ids)
      return {} if allocation_ids.empty?

      Ticket.joins(order: :sponsor_claim)
        .where(inventory_allocation_id: allocation_ids, parent_ticket_id: nil)
        .where(sponsor_claims: { status: SponsorClaim.statuses[:completed] })
        .group(:inventory_allocation_id).count
    end

    def load_pending_draws(allocation_ids)
      return {} if allocation_ids.empty?

      InventoryAllocationDraw.joins(:inventory_hold)
        .where(inventory_allocation_id: allocation_ids)
        .merge(InventoryHold.active.where("inventory_holds.expires_at > ?", Time.current))
        .group(:inventory_allocation_id).sum(:quantity)
    end

    def load_comp_corrections(allocation_ids)
      return [Set.new, Set.new] if allocation_ids.empty?

      old_ticket_ids = Set.new
      pre_link_alloc_ids = Set.new
      SponsorCompCorrection
        .joins("INNER JOIN sponsor_package_lines ON sponsor_package_lines.inventory_allocation_id = sponsor_comp_corrections.inventory_allocation_id")
        .where(inventory_allocation_id: allocation_ids)
        .pluck(
          :inventory_allocation_id,
          :old_ticket_id,
          Arel.sql("sponsor_comp_corrections.created_at < sponsor_package_lines.created_at")
        )
        .each do |alloc_id, old_ticket_id, pre_link|
          old_ticket_ids.add(old_ticket_id)
          pre_link_alloc_ids.add(alloc_id) if pre_link
        end

      [old_ticket_ids, pre_link_alloc_ids]
    end

    def load_pass_children(pass_parent_ids)
      return {} if pass_parent_ids.empty?

      Ticket.where(parent_ticket_id: pass_parent_ids)
        .select(:id, :parent_ticket_id, :event_id, :status)
        .group_by(&:parent_ticket_id)
    end

    def load_night_admissions(root_tickets_by_alloc)
      pass_parent_ids = root_tickets_by_alloc.values.flatten
        .select { |root| active_ticket?(root) && root.pass_parent? }
        .map(&:id)
      children_by_parent = load_pass_children(pass_parent_ids)

      scannable_map = {}

      root_tickets_by_alloc.each do |alloc_id, roots|
        roots.each do |root|
          next unless active_ticket?(root)

          if root.pass_parent?
            children_by_parent.fetch(root.id, []).each do |child|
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
          "((kind = :admit AND reason_code <> 're_entered') OR (kind = :override AND reason_code = 'lead_override_admitted'))",
          admit: AdmissionAction.kinds[:admit], override: AdmissionAction.kinds[:override]
        )
        .where(
          "NOT EXISTS (SELECT 1 FROM admission_actions rev " \
          "WHERE rev.reverses_action_id = admission_actions.id AND rev.kind = :reverse AND rev.result = :accepted)",
          reverse: AdmissionAction.kinds[:reverse], accepted: AdmissionAction.results[:accepted]
        )
        .distinct
        .pluck(:ticket_id, :event_id)

      rows.to_set
    end

    def build_line(line, alloc, roots, guests, claimed, pending, corrected_old_ticket_ids, nights,
      unreconciled_pre_link_activity:, can_view_recipients:, recipients:)
      active_roots = roots.select { |r| active_ticket?(r) }
      returned = if alloc.issued_quantity.zero?
        0
      else
        roots.count { |r| r.cancelled? && !corrected_old_ticket_ids.include?(r.id) }
      end

      # Unredeemed guest assignments and pending checkout draws reduce unclaimed
      # stock because they represent reserved-but-not-yet-issued capacity. Redeemed
      # entries are already counted in issued_quantity by the allocation counters.
      unclaimed = [alloc.quantity - alloc.issued_quantity - alloc.released_quantity -
        pending - guests[:unredeemed] - alloc.offline_reserved_quantity, 0].max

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

      data = {
        allocation_id: alloc.id,
        event_id: line.event_id,
        event_name: line.event.title,
        ticket_type_id: line.ticket_type_id,
        ticket_type_name: line.ticket_type.name,
        per_type_cap: line.per_type_cap,
        held: alloc.quantity,
        assigned: guests[:assigned],
        claimed: claimed,
        gross_issued: alloc.issued_quantity + alloc.corrected_quantity,
        corrections: alloc.corrected_quantity,
        returned: returned,
        net_issued: alloc.issued_quantity - returned,
        unclaimed: unclaimed,
        released: alloc.released_quantity,
        face_value_cents: active_roots.sum { |t| t.face_value_cents.to_i },
        nights: sorted_nights,
        unreconciled_pre_link_activity: unreconciled_pre_link_activity,
        can_view_recipients: can_view_recipients
      }
      data[:recipients] = recipients if can_view_recipients
      data
    end

    def active_ticket?(ticket)
      !ticket.cancelled? && !ticket.transferred?
    end
  end
end

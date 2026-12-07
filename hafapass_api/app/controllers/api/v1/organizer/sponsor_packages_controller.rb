# frozen_string_literal: true

module Api
  module V1
    module Organizer
      class SponsorPackagesController < BaseController
        before_action -> { authorize_organization!(:manage_inventory) }
        before_action :set_package, except: :create

        rescue_from Sponsors::PackageManager::Invalid, ActiveRecord::RecordInvalid, EventTimeParser::ParseError do |error|
          render json: { error: error.message }, status: :unprocessable_entity
        end

        rescue_from Commerce::OrderCreator::CheckoutError do |error|
          render json: { error: error.message }, status: :unprocessable_entity
        end

        # recovery_required is false for a key the server has fenced or bound to
        # another payload, so the client starts a new key. An in-progress or
        # ownership conflict keeps the key for a retry.
        rescue_from CheckoutAttempt::Conflict do |error|
          recovery_required = error.recovery_required && !error.is_a?(CheckoutAttempt::RequestMismatch)
          render json: { error: error.message, recovery_required: recovery_required }, status: :conflict
        end

        rescue_from Sponsors::PackageManager::Forbidden do |error|
          render json: { error: error.message }, status: :forbidden
        end

        rescue_from ActiveRecord::RecordNotFound do
          render json: { error: "Package, sponsor, selling scope, hold or guest assignment not found." }, status: :not_found
        end

        def show
          report = manager.read_stock do |lines, allocations|
            ActiveRecord::Associations::Preloader.new(
              records: lines,
              associations: [{ event: :event_state_changes }, :ticket_type]
            ).call
            @package.as_json(only: %i[id sponsor_id name state claim_deadline_at event_id event_series_id closed_at per_claim_cap])
              .merge(timezone: @package.event&.timezone || "Pacific/Guam", accepts_assignments: @package.accepts_assignments?, cutoff: @package.cutoff?,
                linking_enabled: linking_enabled?, eligible_holds: eligible_holds,
                comp_issuance_enabled: Sponsors::PackageManager.linking_enabled? && @package.accepts_assignments?,
                claim_link_active: @package.sponsor_claim_links.active.exists?,
                public_claims_enabled: Sponsors::ClaimService.policy_enabled?(@package.organization_id),
                comp_correction_enabled: Sponsors::PackageManager.linking_enabled?,
                lines: lines.map { |line| line_json(line, allocations.fetch(line.inventory_allocation_id)) })
          end
          response.headers["Cache-Control"] = "no-store"
          render json: report
        end

        def report
          report_lines = Sponsors::PackageReport.new(@package).call
          can_view_recipients = @package.selling_events.all? { |e| allowed?(:view_attendees, e) }
          report_lines = report_lines.map do |line|
            if can_view_recipients
              line.merge(recipients: recipients_for(line[:allocation_id]))
            else
              line
            end
          end

          totals = build_totals(report_lines)
          response.headers["Cache-Control"] = "no-store"
          render json: {
            package: @package.as_json(only: %i[id sponsor_id name state claim_deadline_at event_id event_series_id closed_at]),
            sponsor: @package.sponsor.as_json(only: %i[id name]),
            lines: report_lines,
            totals: totals,
            can_view_recipients: can_view_recipients
          }
        end

        def create
          unless Sponsors::PackageManager.linking_enabled?
            return render json: { error: "Sponsor packages are currently unavailable." }, status: :unprocessable_entity
          end

          scope = {}
          scope[:event] = current_organization.events.find(params[:event_id]) if params[:event_id].present?
          scope[:event_series] = current_organization.event_series.find(params[:event_series_id]) if params[:event_series_id].present?
          if scope[:event] && !authorize_organization!(:manage_inventory, event: scope[:event])
            return
          end
          package = current_organization.sponsor_packages.create!(params.permit(:name, :per_claim_cap).to_h.merge(scope,
            sponsor: current_organization.sponsors.find(params[:sponsor_id]),
            claim_deadline_at: EventTimeParser.call(params[:claim_deadline_at], timezone: scope[:event]&.timezone || "Pacific/Guam")))
          render json: { id: package.id }, status: :created
        end

        def link
          manager.link!(allocation, per_type_cap: params[:per_type_cap])
          head :no_content
        end

        def unlink
          manager.unlink!(allocation)
          head :no_content
        end

        def open
          manager.open!
          head :no_content
        end

        def close
          manager.close!
          head :no_content
        end

        def extend
          manager.extend!(EventTimeParser.call(params[:claim_deadline_at], timezone: @package.event&.timezone || "Pacific/Guam"))
          head :no_content
        end

        def release
          manager.release!(allocation, quantity: params[:quantity])
          head :no_content
        end

        def assign
          manager.assign!(allocation, assignment_attributes)
          head :created
        end

        def update_assignment
          manager.update_assignment!(assignment, allocation, assignment_attributes)
          head :no_content
        end

        def cancel_assignment
          manager.cancel_assignment!(assignment, allocation)
          head :no_content
        end

        def create_claim_link
          link = Sponsors::ClaimLinkManager.create!(@package, actor: current_user)
          response.headers["Cache-Control"] = "no-store"
          render json: { id: link.id, claim_url: link.claim_url, expires_at: link.expires_at.iso8601 }, status: :created
        end

        def rotate_claim_link
          link = Sponsors::ClaimLinkManager.rotate!(@package, actor: current_user)
          response.headers["Cache-Control"] = "no-store"
          render json: { id: link.id, claim_url: link.claim_url, expires_at: link.expires_at.iso8601 }, status: :created
        end

        def revoke_claim_link
          Sponsors::ClaimLinkManager.revoke!(@package, actor: current_user)
          head :no_content
        end

        def reveal_claim_link
          url = Sponsors::ClaimLinkManager.reveal(@package, actor: current_user)
          response.headers["Cache-Control"] = "no-store"
          render json: { claim_url: url }
        end

        def issue_comps
          result = Sponsors::CompIssuer.call(package: @package, actor: current_user,
            idempotency_key: request.headers["Idempotency-Key"], recipients: comp_recipients)
          ActiveRecord::Associations::Preloader.new(records: result.orders, associations: :order_items).call
          response.headers["Cache-Control"] = "no-store"
          render json: { replayed: result.replayed, issued_order_count: result.orders.size,
            orders: result.orders.map { |order| comp_order_json(order) } }, status: result.replayed ? :ok : :created
        end

        def correct_comp
          ticket = find_correction_ticket!
          result = Sponsors::CorrectComp.call(
            package: @package, ticket: ticket, actor: current_user,
            idempotency_key: request.headers["Idempotency-Key"],
            recipient: correction_recipient
          )
          ActiveRecord::Associations::Preloader.new(records: [result.replacement_order], associations: :order_items).call
          response.headers["Cache-Control"] = "no-store"
          render json: {
            replayed: result.replayed,
            correction_id: result.correction.id,
            old_ticket_id: result.correction.old_ticket_id,
            replacement_order: comp_order_json(result.replacement_order)
          }, status: result.replayed ? :ok : :created
        end

        private

        def set_package
          @package = current_organization.sponsor_packages.find(params[:id])
        end

        def manager
          Sponsors::PackageManager.new(@package, actor: current_user)
        end

        def allocation
          @allocation ||= InventoryAllocation.joins(:ticket_type)
            .where(ticket_types: { event_id: @package.selling_events.select(:id) })
            .find(params[:allocation_id])
        end

        def assignment
          allocation.guest_list_entries.find(params[:entry_id])
        end

        def assignment_attributes
          params.permit(:guest_name, :guest_email, :guest_phone, :notes, :quantity).to_h.symbolize_keys
        end

        # permit drops array elements that are not objects, which would issue the
        # remaining entries with a 201. Check the raw arrays first so any
        # malformed element refuses the whole request.
        def comp_recipients
          recipients = params[:recipients]
          return nil unless recipients.is_a?(Array)

          unless recipients.all? { |entry| entry.is_a?(ActionController::Parameters) } &&
              recipients.all? { |entry| entry[:lines].is_a?(Array) && entry[:lines].all?(ActionController::Parameters) }
            raise Sponsors::PackageManager::Invalid, "Each recipient and ticket line must be an object."
          end

          params.permit(recipients: [:name, :email, :phone, { lines: %i[allocation_id quantity] }]).to_h["recipients"]
        end

        def correction_recipient
          params.permit(:name, :email, :phone).to_h.symbolize_keys
        end

        # No order or waiver credential leaves this response; recipients get
        # theirs by email after the issuance commits.
        def comp_order_json(order)
          items = order.order_items.select(&:item_ticket?)
          { id: order.id, reference: order.reference, event_id: order.event_id, recipient_name: order.buyer_name,
            ticket_count: items.sum(&:quantity), face_value_cents: items.sum { |item| item.face_value_cents.to_i * item.quantity } }
        end

        def linking_enabled?
          Sponsors::PackageManager.linking_enabled? && !@package.cutoff?
        end

        def eligible_holds
          return [] unless linking_enabled?

          Sponsors::PackageManager.eligible_holds(@package).includes(ticket_type: :event)
            .where.not(ticket_type_id: @package.lines.select(:ticket_type_id))
            .order(:id).map do |hold|
              { id: hold.id, name: hold.name, event_name: hold.event.title, ticket_type_name: hold.ticket_type.name }
            end
        end

        def line_json(line, hold)
          stock = hold.report.slice(:id, :name, :quantity, :issued_quantity, :returned_quantity, :net_issued_quantity,
            :corrected_quantity, :released_quantity, :pending_quantity, :guest_quantity, :remaining_quantity, :auto_release_at)
          data = stock.merge(event_id: line.event_id, event_name: line.event.title, ticket_type_name: line.ticket_type.name,
            per_type_cap: line.per_type_cap, can_manage_assignments: allowed?(:manage_attendees, line.event))
          if allowed?(:view_attendees, line.event)
            data[:assignments] = hold.guest_list_entries.order(:id)
              .as_json(only: %i[id guest_name guest_email guest_phone notes quantity redeemed])
          end
          if allowed?(:manage_attendees, line.event) && allowed?(:manage_inventory, line.event)
            comp_tickets = hold.tickets.where(parent_ticket_id: nil)
              .where.not(status: :cancelled)
              .includes(:order, :inventory_retention, child_tickets: [:inventory_retention, :event])
              .where(orders: { source: "sponsor_comp" }).order(:id).to_a
            admitted_ticket_ids = admitted_ticket_ids_for(comp_tickets)
            event_cancelled = line.event.cancelled_or_archived_from_cancelled?
            is_pass_type = line.ticket_type.is_pass?
            data[:issued_comp_tickets] = comp_tickets.map do |ticket|
              members = [ticket, *ticket.child_tickets]
              pass_has_active_eligible_night = !is_pass_type ||
                ticket.child_tickets.any? { |child| !child.cancelled? && child.event.eligible_pass_night? }
              correctable = !event_cancelled && ticket.issued? && pass_has_active_eligible_night &&
                members.none? { |member| ticket_admitted?(member, admitted_ticket_ids) }
              {
                id: ticket.id,
                attendee_name: ticket.attendee_name || ticket.order.buyer_name,
                order_reference: ticket.order.reference,
                correctable: correctable
              }
            end
          end
          data
        end

        def find_correction_ticket!
          active_ticket = Ticket.joins(:inventory_allocation)
            .where(inventory_allocations: { sponsor_package_id: @package.id })
            .find_by(id: params[:ticket_id])
          return active_ticket if active_ticket

          idempotency_key = request.headers["Idempotency-Key"].to_s
          if idempotency_key.present? && idempotency_key.bytesize <= Sponsors::CorrectComp::MAX_KEY_BYTES
            key_digest = Sponsors::CorrectComp.key_digest(@package, idempotency_key)
            correction = SponsorCompCorrection.find_by(
              sponsor_package_id: @package.id,
              old_ticket_id: params[:ticket_id],
              request_key_digest: key_digest
            )
            return correction.old_ticket if correction
          end

          raise ActiveRecord::RecordNotFound
        end

        def admitted_ticket_ids_for(comp_tickets)
          member_ids = comp_tickets.flat_map { |ticket| [ticket.id, *ticket.child_tickets.map(&:id)] }
          return Set.new if member_ids.empty?

          AdmissionAction.where(ticket_id: member_ids).kind_admit.result_accepted.distinct.pluck(:ticket_id).to_set
        end

        def ticket_admitted?(ticket, admitted_ticket_ids)
          ticket.checked_in? || ticket.first_admitted_at.present? || ticket.inventory_retained? ||
            admitted_ticket_ids.include?(ticket.id)
        end

        def recipients_for(allocation_id)
          Ticket.joins(:order).where(inventory_allocation_id: allocation_id, parent_ticket_id: nil)
            .where.not(status: :cancelled)
            .where(orders: { source: Order::COMP_SOURCES })
            .includes(:order).order(:id)
            .map do |t|
              source = t.order.sponsor_claim_id? ? "claim" : "named_comp"
              { name: t.order.buyer_name, email: t.order.buyer_email, ticket_id: t.id, source: source }
            end
        end

        REPORT_SUM_FIELDS = %i[held assigned claimed gross_issued corrections returned net_issued unclaimed released face_value_cents].freeze

        def build_totals(lines)
          totals = REPORT_SUM_FIELDS.index_with { 0 }
          lines.each do |line|
            REPORT_SUM_FIELDS.each { |f| totals[f] += line[f].to_i }
          end
          all_nights = {}
          lines.each do |line|
            (line[:nights] || []).each do |night|
              eid = night[:event_id]
              entry = (all_nights[eid] ||= { event_id: eid, event_name: night[:event_name], scannable_count: 0, checked_in: 0, no_show: 0 })
              entry[:scannable_count] += night[:scannable_count]
              entry[:checked_in] += night[:checked_in]
              entry[:no_show] += night[:no_show]
            end
          end
          totals[:nights] = all_nights.values
          totals
        end

        def allowed?(permission, event)
          OrganizationAuthorization.allowed?(user: current_user, organization: current_organization, permission: permission, event: event)
        end
      end
    end
  end
end

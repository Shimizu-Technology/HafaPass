# frozen_string_literal: true

module RosterImports
  # Configures, updates, pauses, and resumes event-level participant roster issuance.
  # Enforces dedicated hidden $0 non-pass GA ticket type (with no max_per_buyer cap),
  # two distinct dedicated non-box-office holds (bulk + late/walk-up), and strict
  # waiver separation before enabling issuance.
  class ConfigurationManager
    class Error < StandardError
      attr_reader :code, :status

      def initialize(message, code: "configuration_error", status: :unprocessable_entity)
        super(message)
        @code = code
        @status = status
      end
    end

    class << self
      def configure!(organization:, event:, actor:, ticket_type_id:, bulk_inventory_allocation_id:,
        late_inventory_allocation_id:, issuance_cutoff_at: nil, request: nil, at: nil)
        ensure_enabled!

        ActiveRecord::Base.transaction do
          locked_actor = User.lock("FOR NO KEY UPDATE").find(actor.id)
          locked_org = Organization.lock("FOR NO KEY UPDATE").find(organization.id)
          locked_event = Event.lock("FOR NO KEY UPDATE").find(event.id)

          authorize!(actor: locked_actor, organization: locked_org, event: locked_event)

          existing = RosterEventConfiguration.lock("FOR UPDATE").find_by(event_id: locked_event.id)

          parsed_type_id = parse_positive_id(ticket_type_id, "ticket_type_id")
          parsed_bulk_id = parse_positive_id(bulk_inventory_allocation_id, "bulk_inventory_allocation_id")
          parsed_late_id = parse_positive_id(late_inventory_allocation_id, "late_inventory_allocation_id")

          if parsed_bulk_id == parsed_late_id
            raise Error.new("Bulk and late/walk-up holds must be distinct inventory holds.", code: "duplicate_hold")
          end

          ticket_type = locked_event.ticket_types.lock("FOR UPDATE").find_by(id: parsed_type_id)
          unless ticket_type
            raise Error.new("Selected ticket type does not belong to this event.", code: "wrong_ticket_type")
          end

          allocation_ids = [parsed_bulk_id, parsed_late_id].sort
          allocations = InventoryAllocation.where(id: allocation_ids).order(:id).lock("FOR UPDATE").index_by(&:id)
          bulk_hold = allocations[parsed_bulk_id]
          late_hold = allocations[parsed_late_id]

          unless bulk_hold&.ticket_type_id == ticket_type.id && late_hold&.ticket_type_id == ticket_type.id
            raise Error.new("Both holds must belong to the selected reserved roster ticket type.", code: "wrong_inventory_allocation")
          end

          if existing
            immutable_in_use = existing.roster_commit_runs.exists? ||
              existing.roster_manual_requests.exists? ||
              RosterParticipant.where(event_id: locked_event.id).exists?
            if immutable_in_use && (
              existing.ticket_type_id != ticket_type.id ||
              existing.bulk_inventory_allocation_id != bulk_hold.id ||
              existing.late_inventory_allocation_id != late_hold.id
            )
              raise Error.new(
                "Cannot switch the reserved ticket type or holds after roster issuance has started.",
                code: "configuration_locked",
                status: :conflict
              )
            end
          end

          validate_ticket_type!(ticket_type, existing: existing)
          validate_hold!(bulk_hold, label: "Bulk issuance hold", existing: existing)
          validate_hold!(late_hold, label: "Late/walk-up hold", existing: existing)
          validate_waiver_separation!(locked_event, ticket_type)

          now = at || Time.current
          cutoff = parse_cutoff(issuance_cutoff_at, event: locked_event)
          if cutoff && cutoff <= now
            raise Error.new("Issuance cutoff must be in the future.", code: "invalid_cutoff")
          end

          config = existing || RosterEventConfiguration.new(
            organization: locked_org,
            event: locked_event
          )
          config.assign_attributes(
            ticket_type: ticket_type,
            bulk_inventory_allocation: bulk_hold,
            late_inventory_allocation: late_hold,
            configured_by: locked_actor,
            issuance_cutoff_at: cutoff
          )
          config.save!

          AuditLogger.record!(
            action: "roster_issuance.configuration_saved",
            auditable: config,
            actor: locked_actor,
            organization: locked_org,
            event: locked_event,
            metadata: {
              ticket_type_id: ticket_type.id,
              bulk_inventory_allocation_id: bulk_hold.id,
              late_inventory_allocation_id: late_hold.id,
              issuance_cutoff_at: config.issuance_cutoff_at&.iso8601
            }.compact,
            request: request
          )

          config
        end
      end

      def pause!(organization:, event:, actor:, reason: nil, request: nil, at: nil)
        ensure_enabled!

        ActiveRecord::Base.transaction do
          locked_actor = User.lock("FOR NO KEY UPDATE").find(actor.id)
          locked_org = Organization.lock("FOR NO KEY UPDATE").find(organization.id)
          locked_event = Event.lock("FOR NO KEY UPDATE").find(event.id)

          authorize!(actor: locked_actor, organization: locked_org, event: locked_event)

          config = RosterEventConfiguration.lock("FOR UPDATE").find_by(event_id: locked_event.id)
          raise Error.new("Roster issuance is not configured for this event.", code: "not_configured", status: :not_found) unless config

          now = at || Time.current
          pause_reason = reason.to_s.strip.first(200).presence || "operator_paused"
          config.update!(paused_at: config.paused_at || now, pause_reason: pause_reason)

          paused_runs = RosterCommitRun.where(event_id: locked_event.id, status: %w[queued running])
            .order(:id).lock("FOR UPDATE").to_a
          paused_runs.each do |run|
            run.update!(
              status: "paused_operator",
              paused_at: now,
              pause_reason: pause_reason,
              lease_token: nil,
              lease_expires_at: nil
            )
          end

          AuditLogger.record!(
            action: "roster_issuance.paused",
            auditable: config,
            actor: locked_actor,
            organization: locked_org,
            event: locked_event,
            metadata: {
              pause_reason: pause_reason,
              paused_run_ids: paused_runs.map(&:id)
            },
            request: request
          )

          config
        end
      end

      def resume!(organization:, event:, actor:, request: nil, at: nil)
        ensure_enabled!

        ActiveRecord::Base.transaction do
          locked_actor = User.lock("FOR NO KEY UPDATE").find(actor.id)
          locked_org = Organization.lock("FOR NO KEY UPDATE").find(organization.id)
          locked_event = Event.lock("FOR NO KEY UPDATE").find(event.id)

          authorize!(actor: locked_actor, organization: locked_org, event: locked_event)

          config = RosterEventConfiguration.lock("FOR UPDATE").find_by(event_id: locked_event.id)
          raise Error.new("Roster issuance is not configured for this event.", code: "not_configured", status: :not_found) unless config

          now = at || Time.current
          if config.cutoff_passed?(at: now)
            raise Error.new("Issuance cutoff has passed; roster issuance cannot resume.", code: "issuance_cutoff_passed", status: :conflict)
          end

          validate_waiver_separation!(locked_event, config.ticket_type)

          config.update!(paused_at: nil, pause_reason: nil)

          AuditLogger.record!(
            action: "roster_issuance.resumed",
            auditable: config,
            actor: locked_actor,
            organization: locked_org,
            event: locked_event,
            metadata: { ticket_type_id: config.ticket_type_id },
            request: request
          )

          config
        end
      end

      private

      def ensure_enabled!
        return if Config.issuance_enabled?

        raise Config::FeatureDisabledError, "Roster ticket issuance is currently disabled for this environment."
      end

      def authorize!(actor:, organization:, event:)
        unless event.organization_id == organization.id
          raise Error.new("Event does not belong to this organization.", code: "tenant_mismatch", status: :not_found)
        end

        return if Authorization.can_issue?(user: actor, organization: organization, event: event)

        raise Error.new(
          "Only the organization owner or an event-authorized manager can manage roster ticket issuance.",
          code: "forbidden",
          status: :forbidden
        )
      end

      def parse_positive_id(raw, field)
        parsed = Integer(raw.to_s.strip, 10, exception: false)
        return parsed if parsed&.positive?

        raise Error.new("#{field} must be a valid positive ID.", code: "invalid_#{field}")
      end

      def validate_ticket_type!(ticket_type, existing:)
        unless ticket_type.hidden?
          raise Error.new("The reserved roster ticket type must have hidden visibility.", code: "ticket_type_not_hidden")
        end
        unless ticket_type.price_cents.zero?
          raise Error.new("The reserved roster ticket type must be complimentary ($0.00).", code: "ticket_type_not_free")
        end
        if ticket_type.is_pass?
          raise Error.new("Multi-night passes cannot be used as a participant roster ticket type.", code: "ticket_type_is_pass")
        end
        if ticket_type.max_per_buyer.present?
          raise Error.new(
            "Cannot configure a ticket type that already has a per-buyer limit (max_per_buyer).",
            code: "ticket_type_has_buyer_limit"
          )
        end
        if ticket_type.event_seats.exists?
          raise Error.new("Assigned-seating ticket types cannot be used for participant roster issuance.", code: "ticket_type_seated")
        end
        if ticket_type.pricing_tiers.exists?
          raise Error.new("Ticket types with pricing tiers cannot be used for participant roster issuance.", code: "ticket_type_has_tiers")
        end
        if PromoCodeTicketType.where(ticket_type_id: ticket_type.id).exists?
          raise Error.new("Remove this ticket type from all promo and access codes before reserving it for roster issuance.", code: "ticket_type_used_by_promo")
        end
        if GuestListEntry.where(ticket_type_id: ticket_type.id, redeemed: false).exists?
          raise Error.new("Clear unredeemed guest list entries on this ticket type before reserving it for roster issuance.", code: "ticket_type_has_guest_list")
        end
        if InventoryAllocation.where(ticket_type_id: ticket_type.id).where.not(sponsor_package_id: nil).exists?
          raise Error.new("Unlink sponsor package holds on this ticket type before reserving it for roster issuance.", code: "ticket_type_has_sponsor_package")
        end
        if WaitlistOffer.where(ticket_type_id: ticket_type.id).holding_inventory.exists? ||
            WaitlistEntry.where(ticket_type_id: ticket_type.id, status: [:waiting, :offered]).exists?
          raise Error.new("Clear waitlist entries and offers on this ticket type before reserving it for roster issuance.", code: "ticket_type_has_waitlist")
        end
        if RosterEventConfiguration.where(ticket_type_id: ticket_type.id).where.not(id: existing&.id).exists?
          raise Error.new("This ticket type is already reserved for roster issuance.", code: "ticket_type_already_reserved")
        end
      end

      def validate_hold!(hold, label:, existing:)
        if hold.purpose == "box_office" || hold.sales_location.present?
          raise Error.new("#{label} cannot be a box-office or location hold.", code: "invalid_hold_purpose")
        end
        if hold.auto_release_at.present?
          raise Error.new("#{label} cannot have an auto-release schedule.", code: "hold_has_auto_release")
        end
        if hold.guest_list_entries.unredeemed.exists? || hold.offline_reserved_quantity.positive?
          raise Error.new("#{label} cannot have guest assignments or offline cash reservations.", code: "hold_in_use")
        end
        if RosterEventConfiguration.where(
          "bulk_inventory_allocation_id = :id OR late_inventory_allocation_id = :id",
          id: hold.id
        ).where.not(id: existing&.id).exists?
          raise Error.new("#{label} is already reserved by another roster configuration.", code: "hold_already_reserved")
        end
      end

      def validate_waiver_separation!(event, ticket_type)
        conflicting = EventWaiver.where(event_id: event.id, active: true, required: true).any? do |waiver|
          waiver.applies_to_ticket_type?(ticket_type.id)
        end
        return unless conflicting

        raise Error.new(
          "An active required waiver currently applies to the reserved participant roster ticket type (including any event-wide blank-scope waiver). Scope spectator waivers exclusively to non-roster ticket types.",
          code: "conflicting_required_waiver"
        )
      end

      def parse_cutoff(raw, event:)
        return nil if raw.nil? || raw.to_s.strip.empty?

        parsed = raw.is_a?(Time) || raw.is_a?(ActiveSupport::TimeWithZone) ? raw : EventTimeParser.call(raw.to_s, timezone: event.timezone)
        event_end = Config.event_end_anchor(event)
        if event_end && parsed > event_end
          raise Error.new("Issuance cutoff cannot be later than event end.", code: "invalid_cutoff")
        end

        parsed
      rescue EventTimeParser::ParseError => e
        raise Error.new(e.message, code: "invalid_cutoff")
      end
    end
  end
end

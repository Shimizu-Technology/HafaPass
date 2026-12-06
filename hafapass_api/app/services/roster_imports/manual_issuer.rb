# frozen_string_literal: true

module RosterImports
  # Issues a single complimentary participant ticket for pre-event or door manual adds,
  # drawing EXCLUSIVELY from the event's dedicated late/walk-up inventory hold.
  # Supports exact idempotent replay, changed-payload conflict, erased-result refusal,
  # canonical duplicate detection, waiver separation, and optional no-email intent.
  class ManualIssuer
    class Error < StandardError
      attr_reader :code, :status

      def initialize(message, code: "manual_issue_error", status: :unprocessable_entity)
        super(message)
        @code = code
        @status = status
      end
    end

    Result = Data.define(:manual_request, :outcome, :replayed, :participant, :order, :ticket)

    CONTROL_CHAR_REGEX = PreviewBuilder::CONTROL_CHAR_REGEX

    def self.call(**)
      new(**).call
    end

    def initialize(organization:, event:, actor:, idempotency_key:, channel:, display_name:,
      email: nil, issue_without_email: false, source_scope: nil, member_id: nil,
      registration_number: nil, academy: nil, division: nil, ticket_type_id: nil,
      inventory_allocation_id: nil, request: nil, at: nil, before_event_lock: nil)
      @organization = organization
      @event = event
      @actor = actor
      @idempotency_key = idempotency_key.to_s
      @channel = channel.to_s.strip
      @raw_display_name = display_name
      @raw_email = email
      @issue_without_email = (issue_without_email == true || issue_without_email == "true")
      @source_scope = source_scope.nil? ? nil : source_scope.to_s.strip.presence
      @raw_member_id = member_id
      @raw_registration_number = registration_number
      @raw_academy = academy
      @raw_division = division
      @requested_ticket_type_id = parse_optional_id(ticket_type_id)
      @requested_allocation_id = parse_optional_id(inventory_allocation_id)
      @request = request
      @at = at
      @before_event_lock = before_event_lock
    end

    def call
      validated = validate_inputs!
      key_digest = AliasDigest.manual_idempotency_key(event_id: event.id, idempotency_key: idempotency_key)
      request_digest = compute_request_digest(validated)

      Passes::Locking.with_lock_retry do
        Order.transaction do
          # docs/LOCKING.md Rank 0 -> 1 -> 2 -> 2.5 -> 3+
          locked_actor = User.lock("FOR NO KEY UPDATE").find(actor.id)
          locked_org = Organization.lock("FOR NO KEY UPDATE").find(organization.id)
          before_event_lock&.call
          locked_event = Event.lock("FOR NO KEY UPDATE").find(event.id)

          unless locked_event.organization_id == locked_org.id
            raise Error.new("Event does not belong to this organization.", code: "tenant_mismatch", status: :not_found)
          end

          now = at || Time.current
          unless Authorization.can_issue?(user: locked_actor, organization: locked_org, event: locked_event, at: now)
            raise Error.new(
              "Only the organization owner or an event-authorized manager can issue manual roster tickets.",
              code: "forbidden",
              status: :forbidden
            )
          end

          if (existing = RosterManualRequest.lock("FOR UPDATE").find_by(event_id: locked_event.id, idempotency_key_digest: key_digest))
            if existing.erased?
              raise Error.new(
                "This manual issuance result was erased under a verified privacy case and cannot be replayed.",
                code: "erased_manual_result",
                status: :gone
              )
            end
            unless ActiveSupport::SecurityUtils.secure_compare(existing.request_digest, request_digest)
              raise Error.new(
                "Idempotency-Key was already used for a different manual issuance request.",
                code: "idempotency_conflict",
                status: :conflict
              )
            end
            if existing.status == "failed"
              raise Error.new(
                existing.failure_message || "Previous manual issuance failed.",
                code: existing.failure_code || "manual_issue_failed"
              )
            end

            next Result.new(
              manual_request: existing,
              outcome: existing.status,
              replayed: true,
              participant: existing.roster_participant,
              order: existing.order,
              ticket: existing.ticket
            )
          end

          config = RosterEventConfiguration.lock("FOR SHARE").find_by(event_id: locked_event.id)
          unless config
            raise Error.new("Roster issuance is not configured for this event.", code: "not_configured")
          end
          if config.paused?
            raise Error.new("Roster issuance is currently paused for this event.", code: "issuance_paused", status: :conflict)
          end
          if config.cutoff_passed?(at: now)
            raise Error.new("The roster issuance cutoff has passed for this event.", code: "issuance_cutoff_passed", status: :conflict)
          end

          if requested_ticket_type_id.present? && requested_ticket_type_id != config.ticket_type_id
            raise Error.new(
              "Manual roster adds must use the event's reserved participant roster ticket type.",
              code: "wrong_ticket_type"
            )
          end
          if requested_allocation_id.present? && requested_allocation_id != config.late_inventory_allocation_id
            raise Error.new(
              "Manual pre-event and door adds must draw exclusively from the dedicated late/walk-up hold.",
              code: "wrong_inventory_allocation"
            )
          end

          if EventWaiver.where(event_id: locked_event.id, active: true, required: true).any? { |w| w.applies_to_ticket_type?(config.ticket_type_id) }
            raise Error.new(
              "An active required waiver applies to the reserved participant roster ticket type. Remove or scope the waiver before issuing.",
              code: "conflicting_required_waiver"
            )
          end

          member_digest = validated[:member_id] ? AliasDigest.member_id(event_id: locked_event.id, raw_value: validated[:member_id]) : nil
          reg_digest = if validated[:registration_number]
            AliasDigest.registration_number(
              event_id: locked_event.id,
              source_scope: validated[:source_scope],
              raw_value: validated[:registration_number]
            )
          end

          match = ParticipantMatcher.match(
            event_id: locked_event.id,
            source_scope: validated[:source_scope],
            member_id_digest: member_digest,
            registration_number_digest: reg_digest
          )

          if match.state == :conflict
            raise Error.new(
              "Official participant IDs conflict with an existing participant record.",
              code: "conflicting_aliases",
              status: :conflict
            )
          end

          if match.state == :matched
            participant = match.participant
            if participant.voided?
              raise Error.new(
                "This participant's prior complimentary ticket was voided and requires review before re-issuing.",
                code: "previously_voided",
                status: :conflict
              )
            end

            ParticipantMatcher.attach_aliases!(
              participant: participant,
              organization: locked_org,
              event: locked_event,
              source_scope: validated[:source_scope],
              member_id_digest: member_digest,
              registration_number_digest: reg_digest,
              member_id_value: validated[:member_id],
              registration_number_value: validated[:registration_number]
            )

            manual_request = RosterManualRequest.create!(
              organization: locked_org,
              event: locked_event,
              roster_event_configuration: config,
              inventory_allocation_id: config.late_inventory_allocation_id,
              requested_by: locked_actor,
              roster_participant: participant,
              order_id: participant.active_order_id,
              ticket_id: participant.active_ticket_id,
              channel: channel,
              idempotency_key_digest: key_digest,
              request_digest: request_digest,
              status: "already_issued"
            )

            next Result.new(
              manual_request: manual_request,
              outcome: "already_issued",
              replayed: false,
              participant: participant,
              order: participant.active_order,
              ticket: participant.active_ticket
            )
          end

          no_email = validated[:no_email]
          buyer_email = no_email ? Config.roster_placeholder_email : validated[:email]
          email_intent = no_email ? "no_email" : "held"

          order = begin
            Commerce::OrderCreator.call(
              event: locked_event,
              line_items: [{ ticket_type_id: config.ticket_type_id, quantity: 1 }],
              buyer_name: validated[:display_name],
              buyer_email: buyer_email,
              sold_by: locked_actor,
              payment_required: false,
              service_fee: false,
              complimentary: true,
              source: "roster_manual",
              payment_method: "complimentary",
              enforce_buyer_limits: false,
              roster_issuance_context_locked: true,
              inventory_allocation_id: config.late_inventory_allocation_id
            ).order
          rescue Commerce::OrderCreator::StockUnavailable => e
            raise Error.new(e.message, code: "insufficient_hold_capacity", status: :conflict)
          rescue Commerce::OrderCreator::CheckoutError => e
            raise Error.new(e.message, code: "checkout_refused")
          end

          ticket = order.tickets.order(:id).first!

          participant = RosterParticipant.create!(
            organization: locked_org,
            event: locked_event,
            active_order: order,
            active_ticket: ticket,
            display_name: validated[:display_name],
            academy: validated[:academy],
            division: validated[:division],
            asjjf_member_id: validated[:member_id],
            asjjf_gi_registration_number: validated[:source_scope] == "gi" ? validated[:registration_number] : nil,
            asjjf_no_gi_registration_number: validated[:source_scope] == "no_gi" ? validated[:registration_number] : nil,
            contact_email: no_email ? nil : validated[:email],
            contact_hold_state: no_email ? "absent" : "present",
            contact_hold_digest: nil,
            email_delivery_intent: email_intent,
            issuance_status: "issued",
            source_channel: "manual_#{channel}"
          )

          ParticipantMatcher.attach_aliases!(
            participant: participant,
            organization: locked_org,
            event: locked_event,
            source_scope: validated[:source_scope],
            member_id_digest: member_digest,
            registration_number_digest: reg_digest,
            member_id_value: validated[:member_id],
            registration_number_value: validated[:registration_number]
          )

          manual_request = RosterManualRequest.create!(
            organization: locked_org,
            event: locked_event,
            roster_event_configuration: config,
            inventory_allocation_id: config.late_inventory_allocation_id,
            requested_by: locked_actor,
            roster_participant: participant,
            order: order,
            ticket: ticket,
            channel: channel,
            idempotency_key_digest: key_digest,
            request_digest: request_digest,
            status: "issued"
          )

          RosterParticipantTicket.create!(
            organization: locked_org,
            event: locked_event,
            roster_participant: participant,
            order: order,
            ticket: ticket,
            inventory_allocation_id: config.late_inventory_allocation_id,
            roster_manual_request: manual_request,
            issuance_kind: "manual_#{channel}",
            email_intent: email_intent,
            confirmation_state: email_intent,
            status: "active"
          )

          AuditLogger.record!(
            action: "roster_issuance.manual_issued",
            auditable: manual_request,
            actor: locked_actor,
            organization: locked_org,
            event: locked_event,
            metadata: {
              channel: channel,
              email_intent: email_intent,
              order_id: order.id,
              ticket_id: ticket.id,
              inventory_allocation_id: config.late_inventory_allocation_id
            },
            request: request
          )

          Result.new(
            manual_request: manual_request,
            outcome: "issued",
            replayed: false,
            participant: participant,
            order: order,
            ticket: ticket
          )
        end
      end
    end

    private

    attr_reader :organization, :event, :actor, :idempotency_key, :channel, :raw_display_name, :raw_email,
      :issue_without_email, :source_scope, :raw_member_id, :raw_registration_number, :raw_academy, :raw_division,
      :requested_ticket_type_id, :requested_allocation_id, :request, :at, :before_event_lock

    def validate_inputs!
      unless Config.issuance_enabled?
        raise Config::FeatureDisabledError, "Roster ticket issuance is currently disabled for this environment."
      end
      unless Config.encryption_configured?
        raise Config::MissingSecretError, "Active Record encryption must be configured before issuing roster tickets."
      end
      Config.alias_secret!

      if idempotency_key.blank?
        raise Error.new("Idempotency-Key header is required.", code: "idempotency_key_required", status: :bad_request)
      end
      if idempotency_key.bytesize > 255
        raise Error.new("Idempotency-Key is too long.", code: "idempotency_key_too_long")
      end
      unless RosterManualRequest::CHANNELS.include?(channel)
        raise Error.new("Manual issuance channel must be 'pre_event' or 'door'.", code: "invalid_channel")
      end

      display_name = sanitize_text(raw_display_name, max: Config::MAX_NAME_LENGTH, field: "display_name", required: true)
      academy = sanitize_text(raw_academy, max: Config::MAX_ACADEMY_LENGTH, field: "academy", required: false)
      division = sanitize_text(raw_division, max: Config::MAX_DIVISION_LENGTH, field: "division", required: false)
      member_id = sanitize_identifier(raw_member_id, field: "member_id")
      registration_number = sanitize_identifier(raw_registration_number, field: "registration_number")

      if registration_number.present? && !RosterImportPreview::SOURCE_SCOPES.include?(source_scope)
        raise Error.new("source_scope ('gi' or 'no_gi') is required when registration_number is provided.", code: "invalid_source_scope")
      end
      if source_scope.present? && !RosterImportPreview::SOURCE_SCOPES.include?(source_scope)
        raise Error.new("source_scope must be 'gi' or 'no_gi'.", code: "invalid_source_scope")
      end

      trimmed_email = raw_email.to_s.strip
      if issue_without_email
        if trimmed_email.present?
          raise Error.new("Omit email when selecting issue_without_email.", code: "conflicting_email_choice")
        end
        normalized_email = nil
      else
        if trimmed_email.empty?
          raise Error.new("Provide a valid email address or explicitly choose issue_without_email.", code: "email_or_no_email_required")
        end
        if CONTROL_CHAR_REGEX.match?(trimmed_email) || trimmed_email.length > Config::MAX_EMAIL_LENGTH ||
            MessageDelivery.placeholder_email?(trimmed_email) || !PreviewBuilder::EMAIL_REGEX.match?(trimmed_email.downcase)
          raise Error.new("Enter a valid deliverable email address or choose issue_without_email.", code: "invalid_email")
        end
        domain = trimmed_email.downcase.split("@", 2).last
        unless domain.split(".").all? { |label| PreviewBuilder::DOMAIN_LABEL_REGEX.match?(label) }
          raise Error.new("Enter a valid deliverable email address or choose issue_without_email.", code: "invalid_email")
        end
        normalized_email = trimmed_email.downcase
      end

      {
        channel: channel,
        display_name: display_name,
        email: normalized_email,
        no_email: issue_without_email,
        source_scope: source_scope,
        member_id: member_id,
        registration_number: registration_number,
        academy: academy,
        division: division,
        ticket_type_id: requested_ticket_type_id,
        inventory_allocation_id: requested_allocation_id
      }
    end

    def sanitize_text(raw, max:, field:, required:)
      if raw.present? && CONTROL_CHAR_REGEX.match?(raw.to_s)
        raise Error.new("#{field} contains invalid control characters.", code: "control_characters")
      end
      value = raw.to_s.strip.presence
      if required && value.nil?
        raise Error.new("#{field} is required.", code: "missing_#{field}")
      end
      if value && value.length > max
        raise Error.new("#{field} exceeds the #{max}-character limit.", code: "#{field}_too_long")
      end
      value
    end

    def sanitize_identifier(raw, field:)
      if raw.present? && CONTROL_CHAR_REGEX.match?(raw.to_s)
        raise Error.new("#{field} contains invalid control characters.", code: "control_characters")
      end
      AliasDigest.normalize_identifier(raw)
    end

    def parse_optional_id(raw)
      return nil if raw.nil? || raw.to_s.strip.empty?

      parsed = Integer(raw.to_s.strip, 10, exception: false)
      return parsed if parsed&.positive?

      raise Error.new("Invalid numeric identifier supplied.", code: "invalid_id")
    end

    def compute_request_digest(validated)
      AliasDigest.manual_request_payload(
        event_id: event.id,
        payload: {
          event_id: event.id,
          channel: validated[:channel],
          display_name: validated[:display_name],
          email: validated[:email],
          no_email: validated[:no_email],
          source_scope: validated[:source_scope],
          member_id: validated[:member_id],
          registration_number: validated[:registration_number],
          academy: validated[:academy],
          division: validated[:division],
          ticket_type_id: validated[:ticket_type_id],
          inventory_allocation_id: validated[:inventory_allocation_id]
        }
      )
    end
  end
end

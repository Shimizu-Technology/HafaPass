# frozen_string_literal: true

require "digest"
require "securerandom"

module RosterImports
  # Corrects a participant's confirmation recipient address on a held or released
  # roster ticket:
  # - Verified unsent delivery: cancels and supersedes the old delivery so it can
  #   NEVER dispatch, updates order/ticket/participant email, and queues one paced
  #   replacement delivery.
  # - Provider-accepted delivery: requires/performs credential rotation (guest
  #   order access version, ticket scan + display credential versions, and
  #   event.admission_manifest_generation) before issuing one paced replacement.
  # - Unconfirmed unknown or in-flight delivery: fails closed and directs staff
  #   to reconcile the unknown attempt first.
  #
  # Lock order (docs/LOCKING.md):
  # Actor (rank 0) -> Organization (FOR NO KEY UPDATE, rank 1)
  # -> Event (FOR UPDATE when rotating credentials, else FOR NO KEY UPDATE, rank 2)
  # -> Order (FOR UPDATE, rank 3) -> Ticket (FOR UPDATE, rank 3a)
  # -> RosterParticipant (FOR UPDATE, if present) -> RosterParticipantTicket (FOR UPDATE)
  # -> MessageDelivery (FOR UPDATE, if present).
  class RecipientCorrector
    class Error < StandardError
      attr_reader :code, :status

      def initialize(message, code: "recipient_correction_error", status: :unprocessable_entity)
        super(message)
        @code = code
        @status = status
      end
    end

    CONTROL_CHAR_REGEX = /[\u0000-\u001F\u007F]/
    MAX_EMAIL_LENGTH = 254
    MAX_REFERENCE_LENGTH = 128

    Result = Data.define(
      :participant_ticket_id,
      :order_id,
      :previous_delivery_id,
      :replacement_delivery_id,
      :credentials_rotated,
      :manifest_generation,
      :correction_reference,
      :scheduled_at
    )

    def self.call(**)
      new(**).call
    end

    def initialize(organization:, event:, actor:, new_email:, participant_ticket_id: nil, order_id: nil,
      rotate_credentials: nil, reason: nil, correction_reference: nil, request: nil, at: nil)
      @organization = organization
      @event = event
      @actor = actor
      @new_email = new_email
      @participant_ticket_id = Integer(participant_ticket_id.to_s.strip, 10, exception: false)
      @order_id = Integer(order_id.to_s.strip, 10, exception: false)
      @rotate_credentials = rotate_credentials
      @reason = reason.to_s.strip.first(250).presence
      @correction_reference = normalize_reference(correction_reference)
      @request = request
      @at = at
    end

    def call
      ensure_feature_enabled!
      ensure_authorized!
      normalized_email = validate_email!
      target_id = resolve_target_id!

      result = nil
      replacement_to_enqueue = nil
      rotated_ticket_id = nil

      ActiveRecord::Base.transaction do
        User.lock("FOR NO KEY UPDATE").find(actor.id)
        locked_org = Organization.lock("FOR NO KEY UPDATE").find(organization.id)
        # Lock event FOR UPDATE so conditional credential rotation can bump
        # admission_manifest_generation without upgrading the event lock later.
        locked_event = Event.lock("FOR UPDATE").find_by!(id: event.id, organization_id: locked_org.id)

        ensure_feature_enabled!
        ensure_authorized!(locked_org, locked_event)
        now = at || Time.current

        if locked_event.cancelled? || locked_event.archived?
          raise Error.new("Cannot correct roster recipient for a cancelled or archived event.", code: "event_unavailable")
        end

        pt_lookup = RosterParticipantTicket.find_by!(id: target_id, organization_id: locked_org.id, event_id: locked_event.id)
        locked_order = Order.lock("FOR UPDATE").find_by!(id: pt_lookup.order_id, event_id: locked_event.id)
        locked_ticket = Ticket.lock("FOR UPDATE").find_by!(id: pt_lookup.ticket_id, order_id: locked_order.id)
        locked_participant = if pt_lookup.roster_participant_id.present?
          RosterParticipant.lock("FOR UPDATE").find_by(id: pt_lookup.roster_participant_id)
        end
        locked_pt = RosterParticipantTicket.lock("FOR UPDATE").find(pt_lookup.id)
        # Lock the active delivery together with every other ticket email for
        # this order (for example a separate fulfillment_resend) in ID order.
        related_deliveries = MessageDelivery
          .where(order_id: locked_order.id)
          .where("template IN (?) OR roster_participant_ticket_id = ? OR id = ?",
            MessageDelivery::TICKET_EMAIL_TEMPLATES, locked_pt.id, locked_pt.active_message_delivery_id)
          .order(:id)
          .lock("FOR UPDATE")
          .to_a
        old_delivery = if locked_pt.active_message_delivery_id.present?
          related_deliveries.find { |d| d.id == locked_pt.active_message_delivery_id } ||
            MessageDelivery.lock("FOR UPDATE").find_by(id: locked_pt.active_message_delivery_id)
        end
        sibling_deliveries = related_deliveries.reject { |d| d.id == old_delivery&.id }

        if locked_pt.erased? || locked_participant&.erased?
          raise Error.new("Participant roster record was erased; recipient cannot be corrected.", code: "participant_erased")
        end
        if locked_pt.voided? || locked_order.cancelled? || locked_order.refunded? || locked_order.expired?
          raise Error.new("Participant ticket or order is voided/cancelled; recipient cannot be corrected.", code: "ticket_voided")
        end
        if locked_pt.no_email? || locked_order.roster_no_email?
          raise Error.new("Participant is marked no-email; no-email door tickets do not send confirmation mail.", code: "no_email_participant")
        end
        if locked_order.user_id.present?
          raise Error.new("Order has already been claimed by an account; recipient cannot be changed here.", code: "order_claimed", status: :conflict)
        end

        previous_email = locked_order.buyer_email.to_s.strip.downcase
        if old_delivery.present?
          if old_delivery.active_send_lease?(now)
            raise Error.new(
              "The current delivery is in flight; wait for its send lease to settle before correcting the recipient.",
              code: "delivery_in_flight",
              status: :conflict
            )
          end
          if old_delivery.unconfirmed_provider_result?
            raise Error.new(
              "The current delivery has an unconfirmed provider outcome; reconcile or replay the unknown attempt before correcting.",
              code: "reconciliation_required",
              status: :conflict
            )
          end
          if old_delivery.superseded? || MessageDelivery.exists?(supersedes_message_delivery_id: old_delivery.id)
            raise Error.new(
              "This delivery has already been superseded by a replacement.",
              code: "already_replaced",
              status: :conflict
            )
          end
        end

        if sibling_deliveries.any? { |d| d.active_send_lease?(now) }
          raise Error.new(
            "Another ticket email for this order is in flight; wait for its send lease to settle before correcting the recipient.",
            code: "delivery_in_flight",
            status: :conflict
          )
        end

        # Credentials sent anywhere other than the new address since the last
        # roster rotation (including earlier replacements and resends) must be
        # rotated; an unknown sibling attempt may have been accepted.
        provider_exposed = credentials_exposed_elsewhere?(
          [old_delivery, *sibling_deliveries].compact,
          recipient: normalized_email,
          ticket: locked_ticket
        )
        should_rotate = if provider_exposed
          if @rotate_credentials == false || @rotate_credentials.to_s == "false"
            raise Error.new(
              "Credential rotation is required when correcting a recipient after provider acceptance.",
              code: "credential_rotation_required",
              status: :unprocessable_entity
            )
          end
          true
        else
          @rotate_credentials == true || @rotate_credentials.to_s == "true"
        end

        if locked_pt.confirmation_released? && Config.mail_expired?(event: locked_event, at: now)
          raise Error.new(
            "Event has ended; replacement confirmation mail cannot be sent.",
            code: "event_mail_expired",
            status: :unprocessable_entity
          )
        end

        # Update canonical order, ticket, and participant recipient fields under lock.
        locked_order.update!(buyer_email: normalized_email)
        ticket_updates = {}
        ticket_updates[:attendee_email] = normalized_email if locked_ticket.attendee_email.blank? || locked_ticket.attendee_email.casecmp?(previous_email)
        if locked_ticket.holder_user_id.nil? && (locked_ticket.holder_email.blank? || locked_ticket.holder_email.casecmp?(previous_email))
          ticket_updates[:holder_email] = normalized_email
        end
        locked_ticket.update!(ticket_updates) if ticket_updates.any?

        if locked_participant
          locked_participant.update!(
            contact_email: normalized_email,
            contact_hold_state: "present",
            contact_hold_digest: nil
          )
        end

        # Rotate exposed credentials (guest order link, QR scan credential, display
        # credential) and bump event.admission_manifest_generation atomically.
        if should_rotate
          rotate_credentials_locked!(event: locked_event, order: locked_order, ticket: locked_ticket)
          rotated_ticket_id = locked_ticket.id
        elsif locked_pt.confirmation_released? && locked_order.user_id.nil? && locked_order.guest_access_revoked_at.nil?
          GuestOrderAccess.issue!(locked_order)
        end

        replacement = nil
        if locked_pt.confirmation_released?
          if old_delivery
            supersede_attrs = {
              superseded_at: now,
              superseded_reason: should_rotate ? "recipient_corrected_with_rotation" : "recipient_corrected",
              correction_reference: correction_reference,
              send_lease_token: nil,
              send_lease_expires_at: nil
            }
            if old_delivery.provider_id.blank? && %w[queued failed].include?(old_delivery.status)
              supersede_attrs[:status] = :cancelled
              supersede_attrs[:last_error] = "Superseded by recipient correction"
            end
            old_delivery.update!(supersede_attrs)
          end

          replacement = create_replacement_delivery!(
            order: locked_order,
            event: locked_event,
            ticket: locked_ticket,
            pt: locked_pt,
            old_delivery: old_delivery,
            recipient: normalized_email,
            rotated: should_rotate,
            now: now
          )
          replacement_to_enqueue = replacement if replacement.queued?
        end

        locked_pt.update!(
          active_message_delivery_id: replacement ? replacement.id : locked_pt.active_message_delivery_id,
          last_corrected_at: now,
          last_corrected_by_id: actor.id,
          last_correction_reference: correction_reference
        )

        AuditLogger.record!(
          action: "roster_mail.recipient_corrected",
          auditable: locked_order,
          organization: locked_org,
          event: locked_event,
          actor: actor,
          request: request,
          metadata: {
            roster_participant_ticket_id: locked_pt.id,
            previous_delivery_id: old_delivery&.id,
            replacement_delivery_id: replacement&.id,
            credentials_rotated: should_rotate,
            manifest_generation: locked_event.reload.admission_manifest_generation,
            correction_reference: correction_reference,
            reason: reason
          }.compact
        )

        result = Result.new(
          participant_ticket_id: locked_pt.id,
          order_id: locked_order.id,
          previous_delivery_id: old_delivery&.id,
          replacement_delivery_id: replacement&.id,
          credentials_rotated: should_rotate,
          manifest_generation: locked_event.admission_manifest_generation,
          correction_reference: correction_reference,
          scheduled_at: nil
        )
      end

      Wallet::PassSync.tickets_changed([rotated_ticket_id]) if rotated_ticket_id
      if replacement_to_enqueue
        scheduled_at = MailPacer.enqueue!(replacement_to_enqueue)
        result = Result.new(
          participant_ticket_id: result.participant_ticket_id,
          order_id: result.order_id,
          previous_delivery_id: result.previous_delivery_id,
          replacement_delivery_id: result.replacement_delivery_id,
          credentials_rotated: result.credentials_rotated,
          manifest_generation: result.manifest_generation,
          correction_reference: result.correction_reference,
          scheduled_at: scheduled_at
        )
      end

      result
    rescue ActiveRecord::RecordNotUnique
      raise Error.new("This delivery has already been superseded by a replacement.", code: "already_replaced", status: :conflict)
    end

    private

    attr_reader :organization, :event, :actor, :new_email, :participant_ticket_id, :order_id,
      :reason, :correction_reference, :request, :at

    def ensure_feature_enabled!
      return if Config.mail_release_enabled?

      raise Config::FeatureDisabledError,
        "Roster confirmation mail release is disabled in this environment (ROSTER_IMPORT_MAIL_RELEASE_ENABLED=true required)."
    end

    def ensure_authorized!(org = organization, evt = event)
      return if Authorization.can_issue?(user: actor, organization: org, event: evt)

      raise Error.new(
        "Only the organization owner or an event-authorized manager can correct roster recipients.",
        code: "forbidden",
        status: :forbidden
      )
    end

    def validate_email!
      raw = new_email.to_s
      if raw.match?(CONTROL_CHAR_REGEX)
        raise Error.new("Recipient email contains invalid control characters.", code: "invalid_email")
      end

      normalized = raw.strip.downcase
      if normalized.blank? || normalized.bytesize > MAX_EMAIL_LENGTH ||
          !URI::MailTo::EMAIL_REGEXP.match?(normalized) ||
          MessageDelivery.placeholder_email?(normalized)
        raise Error.new("A valid deliverable recipient email address is required.", code: "invalid_email")
      end

      normalized
    end

    def resolve_target_id!
      scope = RosterParticipantTicket.where(organization_id: organization.id, event_id: event.id)
      record = if participant_ticket_id&.positive?
        scope.find_by(id: participant_ticket_id)
      elsif order_id&.positive?
        scope.find_by(order_id: order_id)
      end
      return record.id if record

      raise Error.new("Roster participant ticket not found for this event.", code: "not_found", status: :not_found)
    end

    def rotate_credentials_locked!(event:, order:, ticket:)
      GuestOrderAccess.issue!(order, rotate: true) if order.user_id.nil?
      ticket.increment!(:scan_credential_version)
      ticket.increment!(:display_credential_version)
      Event.where(id: event.id).update_all("admission_manifest_generation = admission_manifest_generation + 1")

      AuditLogger.record!(
        action: "ticket.scan_credential_rotated",
        auditable: ticket,
        organization: event.organization,
        event: event,
        actor: actor,
        request: request,
        metadata: { changed_fields: ["scan_credential_version"], correction_reference: correction_reference }
      )
      AuditLogger.record!(
        action: "ticket.display_credential_revoked",
        auditable: ticket,
        organization: event.organization,
        event: event,
        actor: actor,
        request: request,
        metadata: { changed_fields: ["display_credential_version"], correction_reference: correction_reference }
      )
    end

    def credentials_exposed_elsewhere?(deliveries, recipient:, ticket:)
      rotated_at = AuditLog.where(action: "ticket.scan_credential_rotated", auditable_type: "Ticket", auditable_id: ticket.id)
        .where("metadata ? 'correction_reference'")
        .maximum(:occurred_at)
      deliveries.any? do |delivery|
        exposed = delivery.provider_id.present? ||
          delivery.sent? || delivery.delivered? || delivery.delayed? ||
          delivery.bounced? || delivery.complained? || delivery.unconfirmed_provider_result?
        next false unless exposed
        next false if delivery.recipient.to_s.strip.downcase == recipient

        exposed_at = delivery.provider_attempted_at || delivery.sent_at || delivery.created_at
        rotated_at.nil? || exposed_at >= rotated_at
      end
    end

    def create_replacement_delivery!(order:, event:, ticket:, pt:, old_delivery:, recipient:, rotated:, now:)
      privacy_suppressed = PrivacyEmailSuppression.for?(recipient)
      metadata = {
        "roster_release" => true,
        "roster_participant_ticket_id" => pt.id,
        "correction_reference" => correction_reference,
        "credentials_rotated" => rotated
      }
      metadata["supersedes_message_delivery_id"] = old_delivery.id if old_delivery
      idempotency_key = if old_delivery
        "order-confirmation/#{order.id}/replacement/#{old_delivery.id}"
      else
        "order-confirmation/#{order.id}/correction/#{Digest::SHA256.hexdigest(correction_reference).first(24)}"
      end
      digest_source = ["order_confirmation", recipient, order.cache_key_with_version,
        ticket.id, event.cache_key_with_version, metadata.to_json].join("|")

      MessageDelivery.create!(
        order: order,
        ticket: ticket,
        event: event,
        roster_participant_ticket: pt,
        supersedes_message_delivery: old_delivery,
        requested_by: actor,
        channel: "email",
        template: "order_confirmation",
        delivery_lane: "bulk_transactional",
        recipient: privacy_suppressed ? "deleted@privacy.invalid" : recipient,
        provider: EmailService.default_delivery_provider,
        payload_digest: Digest::SHA256.hexdigest(digest_source),
        idempotency_key: idempotency_key,
        release_reference: pt.confirmation_release_reference,
        correction_reference: correction_reference,
        metadata: privacy_suppressed ? {} : metadata,
        status: privacy_suppressed ? :suppressed : :queued,
        suppressed_at: privacy_suppressed ? now : nil,
        last_error: privacy_suppressed ? "Privacy deletion suppression" : nil
      )
    end

    def normalize_reference(raw)
      cleaned = raw.to_s.strip.gsub(/[^a-zA-Z0-9._:\/-]/, "")
      cleaned.present? ? cleaned.first(MAX_REFERENCE_LENGTH) : "roster-correction/#{SecureRandom.uuid}"
    end
  end
end

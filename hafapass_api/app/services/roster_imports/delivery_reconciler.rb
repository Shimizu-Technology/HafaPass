# frozen_string_literal: true

require "digest"
require "securerandom"

module RosterImports
  # Reconciles accepted or unknown roster confirmation attempts, replays eligible
  # unknown attempts with byte-identical provider content and idempotency key
  # (#319 contract), rotates exposed credentials (advancing manifest generation),
  # and authorizes at most one replacement delivery when eligible.
  class DeliveryReconciler
    class Error < StandardError
      attr_reader :code, :status

      def initialize(message, code: "delivery_reconciliation_error", status: :unprocessable_entity)
        super(message)
        @code = code
        @status = status
      end
    end

    RECONCILE_OUTCOMES = %w[accepted not_sent rotate_only].freeze
    MAX_REFERENCE_LENGTH = 128

    ReplayResult = Data.define(:delivery_id, :idempotency_key, :wire_body_digest, :scheduled_at)
    ReconcileResult = Data.define(
      :delivery_id,
      :outcome,
      :status,
      :provider_id,
      :credentials_rotated,
      :manifest_generation,
      :correction_reference
    )
    ReplacementResult = Data.define(
      :previous_delivery_id,
      :replacement_delivery_id,
      :recipient,
      :credentials_rotated,
      :manifest_generation,
      :correction_reference,
      :scheduled_at
    )

    class << self
      # Replays an eligible unknown-outcome roster delivery with its EXACT
      # frozen wire body and original idempotency key, routed through the paced
      # bulk transactional lane.
      def replay_unknown!(organization:, event:, actor:, delivery_id:, request: nil, at: nil)
        ensure_feature_enabled!
        ensure_authorized!(actor: actor, organization: organization, event: event)

        delivery = nil
        pending_slot = nil
        ActiveRecord::Base.transaction do
          User.lock("FOR NO KEY UPDATE").find(actor.id)
          locked_org = Organization.lock("FOR NO KEY UPDATE").find(organization.id)
          locked_event = Event.lock("FOR NO KEY UPDATE").find_by!(id: event.id, organization_id: locked_org.id)
          ensure_feature_enabled!
          ensure_authorized!(actor: actor, organization: locked_org, event: locked_event)

          now = at || Time.current
          delivery = MessageDelivery.lock("FOR UPDATE").find_by(id: delivery_id, event_id: locked_event.id)
          raise Error.new("Roster delivery not found for this event.", code: "not_found", status: :not_found) unless delivery
          unless delivery.bulk_transactional? || delivery.roster_participant_ticket_id.present?
            raise Error.new("Delivery does not belong to the roster confirmation lane.", code: "not_roster_delivery")
          end

          if delivery.active_send_lease?(now)
            raise Error.new("Delivery is currently in flight; wait for its send lease to expire.", code: "delivery_in_flight", status: :conflict)
          end
          if delivery.provider_id.present? || MessageDeliveryJob.terminal?(delivery)
            raise Error.new("Delivery is already settled or terminal and cannot be replayed.", code: "delivery_terminal", status: :conflict)
          end
          unless delivery.unconfirmed_provider_result?
            raise Error.new("Only unconfirmed unknown-outcome deliveries can use unknown replay.", code: "not_unknown_outcome")
          end
          if delivery.content_replay_blocked?
            raise Error.new("Delivery content replay is blocked (#{delivery.content_replay_block_reason}).", code: "content_replay_blocked")
          end
          if delivery.provider_replay_expired?(now)
            raise Error.new("Provider replay window has expired; reconcile the attempt before authorizing a replacement.", code: "replay_window_expired")
          end
          if (reason = MailReleaser.delivery_ineligibility_reason(delivery, at: now))
            raise Error.new(reason, code: "delivery_ineligible")
          end

          if delivery.provider == "resend"
            EmailService.verify_transport_context!(delivery)
            MessageWirePayload.verify!(delivery, delivery.effective_outbound_payload)
          end

          # A replay already waiting on its reserved slot keeps that slot: a
          # repeated request must not consume more shared capacity or push the
          # pending replay later. Without a pending job, reserve again so a lost
          # enqueue stays retryable.
          expires_at = replay_window_expires_at(delivery)
          if delivery.replay_requested_at.present? && delivery.paced_slot_at.present? &&
              MailPacer.job_pending?(delivery.id)
            # A 429 cooldown can push the pending slot past the provider
            # deadline; the worker would then refuse the replay.
            effective_slot = [delivery.paced_slot_at, EmailRateSlot.peek_backoff_until].compact.max
            if expires_at && effective_slot >= expires_at
              raise Error.new(
                "The pending replay slot falls outside the provider replay window; reconcile the attempt instead.",
                code: "replay_window_expired"
              )
            end
            pending_slot = effective_slot
            next
          end

          if expires_at && next_paced_slot_estimate(now) >= expires_at
            raise Error.new(
              "The next paced send slot falls outside the provider replay window; reconcile the attempt instead.",
              code: "replay_window_expired"
            )
          end

          delivery.update_columns(replay_requested_at: now, updated_at: now)
          AuditLogger.record!(
            action: "roster_mail.unknown_replayed",
            auditable: delivery,
            organization: locked_org,
            event: locked_event,
            actor: actor,
            request: request,
            metadata: {
              message_delivery_id: delivery.id,
              roster_participant_ticket_id: delivery.roster_participant_ticket_id,
              wire_body_digest: delivery.wire_body_digest
            }.compact
          )
        end

        scheduled_at = pending_slot || MailPacer.enqueue!(delivery)
        ReplayResult.new(
          delivery_id: delivery.id,
          idempotency_key: delivery.idempotency_key,
          wire_body_digest: delivery.wire_body_digest,
          scheduled_at: scheduled_at
        )
      rescue EmailService::TransportContextChanged, MessageWirePayload::Unavailable => e
        raise Error.new(e.message, code: "wire_content_unavailable")
      end

      # Reconciles an accepted or unknown attempt and rotates exposed credentials
      # (advancing event.admission_manifest_generation) when requested.
      def reconcile!(organization:, event:, actor:, delivery_id:, outcome:, provider_id: nil,
        rotate_credentials: false, reason: nil, correction_reference: nil, request: nil, at: nil)
        ensure_feature_enabled!
        ensure_authorized!(actor: actor, organization: organization, event: event)

        normalized_outcome = outcome.to_s.strip
        unless RECONCILE_OUTCOMES.include?(normalized_outcome)
          raise Error.new("outcome must be one of: #{RECONCILE_OUTCOMES.join(', ')}.", code: "invalid_outcome")
        end

        ref = normalize_reference(correction_reference)
        rotate_only = normalized_outcome == "rotate_only"
        should_rotate = rotate_credentials == true || rotate_credentials.to_s == "true" || rotate_only
        rotated_ticket_id = nil
        delivery_for_receipts = nil
        result = nil

        ActiveRecord::Base.transaction do
          User.lock("FOR NO KEY UPDATE").find(actor.id)
          locked_org = Organization.lock("FOR NO KEY UPDATE").find(organization.id)
          locked_event = Event.lock("FOR UPDATE").find_by!(id: event.id, organization_id: locked_org.id)
          ensure_feature_enabled!
          ensure_authorized!(actor: actor, organization: locked_org, event: locked_event)

          now = at || Time.current
          delivery_lookup = MessageDelivery.find_by(id: delivery_id, event_id: locked_event.id)
          raise Error.new("Roster delivery not found for this event.", code: "not_found", status: :not_found) unless delivery_lookup
          unless delivery_lookup.bulk_transactional? || delivery_lookup.roster_participant_ticket_id.present?
            raise Error.new("Delivery does not belong to the roster confirmation lane.", code: "not_roster_delivery")
          end

          locked_order = delivery_lookup.order_id.present? ? Order.lock("FOR UPDATE").find_by(id: delivery_lookup.order_id) : nil
          locked_ticket = delivery_lookup.ticket_id.present? ? Ticket.lock("FOR UPDATE").find_by(id: delivery_lookup.ticket_id) : nil
          locked_pt = if delivery_lookup.roster_participant_ticket_id.present?
            RosterParticipantTicket.lock("FOR UPDATE").find_by(id: delivery_lookup.roster_participant_ticket_id)
          end
          locked_delivery = MessageDelivery.lock("FOR UPDATE").find(delivery_lookup.id)

          if locked_delivery.active_send_lease?(now)
            raise Error.new("Delivery is currently in flight; wait for its send lease to settle.", code: "delivery_in_flight", status: :conflict)
          end

          case normalized_outcome
          when "accepted"
            unless provider_attempt_evidence?(locked_delivery)
              raise Error.new(
                "Delivery has no provider attempt to reconcile as accepted.",
                code: "no_provider_attempt",
                status: :conflict
              )
            end
            cleaned_provider_id = provider_id.to_s.strip.presence || locked_delivery.provider_id.to_s.strip.presence
            if cleaned_provider_id.blank?
              raise Error.new("A non-blank provider_id is required when reconciling as accepted.", code: "provider_id_required")
            end
            if locked_delivery.provider_id.present? && locked_delivery.provider_id != cleaned_provider_id
              raise Error.new("Provider ID does not match the recorded provider message ID.", code: "provider_id_mismatch", status: :conflict)
            end

            attrs = {
              provider_id: cleaned_provider_id,
              provider_outcome_unknown: false,
              reconciled_at: now,
              send_lease_token: nil,
              send_lease_expires_at: nil,
              correction_reference: ref
            }
            # Recovery may cancel a reconciled unknown attempt; staff can still
            # confirm the provider accepted it so pending receipts settle.
            if %w[queued failed cancelled].include?(locked_delivery.status)
              attrs[:status] = :sent
              attrs[:sent_at] = locked_delivery.sent_at || now
              attrs[:failed_at] = nil
              attrs[:last_error] = nil
            end
            locked_delivery.update!(attrs)
            delivery_for_receipts = locked_delivery

          when "not_sent"
            if locked_delivery.provider_id.present? || locked_delivery.sent? || locked_delivery.delivered?
              raise Error.new("Cannot reconcile an already provider-accepted delivery as not_sent.", code: "already_accepted", status: :conflict)
            end

            attrs = {
              provider_outcome_unknown: false,
              reconciled_at: now,
              send_lease_token: nil,
              send_lease_expires_at: nil,
              correction_reference: ref
            }
            if locked_delivery.queued? || locked_delivery.failed?
              attrs[:status] = :failed
              attrs[:failed_at] = locked_delivery.failed_at || now
              attrs[:last_error] = reason.to_s.strip.presence || "Reconciled as not accepted by provider"
            end
            locked_delivery.update!(attrs)

          when "rotate_only"
            unless locked_delivery.provider_id.present? || locked_delivery.sent? || locked_delivery.delivered? ||
                locked_delivery.bounced? || locked_delivery.complained? || locked_delivery.unconfirmed_provider_result?
              raise Error.new("Delivery has no accepted or uncertain attempt requiring credential rotation.", code: "rotation_not_applicable")
            end
            locked_delivery.update!(reconciled_at: now, correction_reference: ref)
          end

          if should_rotate && locked_order && locked_ticket && !locked_pt&.erased? && !locked_pt&.voided?
            rotate_credentials_locked!(
              event: locked_event,
              order: locked_order,
              ticket: locked_ticket,
              actor: actor,
              correction_reference: ref,
              request: request
            )
            rotated_ticket_id = locked_ticket.id
          end

          AuditLogger.record!(
            action: rotate_only ? "roster_mail.credentials_rotated" : "roster_mail.delivery_reconciled",
            auditable: locked_delivery,
            organization: locked_org,
            event: locked_event,
            actor: actor,
            request: request,
            metadata: {
              message_delivery_id: locked_delivery.id,
              roster_participant_ticket_id: locked_pt&.id,
              reconcile_outcome: normalized_outcome,
              provider_id: locked_delivery.provider_id,
              credentials_rotated: rotated_ticket_id.present?,
              manifest_generation: locked_event.reload.admission_manifest_generation,
              correction_reference: ref,
              reason: reason.to_s.strip.first(250).presence
            }.compact
          )

          result = ReconcileResult.new(
            delivery_id: locked_delivery.id,
            outcome: normalized_outcome,
            status: locked_delivery.status,
            provider_id: locked_delivery.provider_id,
            credentials_rotated: rotated_ticket_id.present?,
            manifest_generation: locked_event.admission_manifest_generation,
            correction_reference: ref
          )
        end

        if delivery_for_receipts
          MessageProviderEventProcessor.reconcile_for!(delivery_for_receipts)
          # A settled pending receipt can move the row past the status captured
          # under lock (for example sent -> delivered); report the persisted state.
          result = result.with(status: MessageDelivery.where(id: delivery_for_receipts.id).pick(:status))
        end
        Wallet::PassSync.tickets_changed([rotated_ticket_id]) if rotated_ticket_id
        result
      end

      # Authorizes EXACTLY ONE replacement delivery for an eligible settled or
      # reconciled roster delivery (enforced by unique partial index on
      # supersedes_message_delivery_id).
      def authorize_replacement!(organization:, event:, actor:, delivery_id:, new_email: nil,
        rotate_credentials: false, reason: nil, correction_reference: nil, request: nil, at: nil)
        ensure_feature_enabled!
        ensure_authorized!(actor: actor, organization: organization, event: event)

        ref = normalize_reference(correction_reference)
        cleaned_email = new_email.present? ? validate_email!(new_email) : nil
        rotated_ticket_id = nil
        replacement_to_enqueue = nil
        result = nil

        ActiveRecord::Base.transaction do
          User.lock("FOR NO KEY UPDATE").find(actor.id)
          locked_org = Organization.lock("FOR NO KEY UPDATE").find(organization.id)
          locked_event = Event.lock("FOR UPDATE").find_by!(id: event.id, organization_id: locked_org.id)
          ensure_feature_enabled!
          ensure_authorized!(actor: actor, organization: locked_org, event: locked_event)

          now = at || Time.current
          if locked_event.cancelled? || locked_event.archived?
            raise Error.new("Cannot authorize replacement mail for a cancelled or archived event.", code: "event_unavailable")
          end
          if Config.mail_expired?(event: locked_event, at: now)
            raise Error.new("Event has ended; replacement confirmation mail cannot be authorized.", code: "event_mail_expired")
          end

          delivery_lookup = MessageDelivery.find_by(id: delivery_id, event_id: locked_event.id)
          raise Error.new("Roster delivery not found for this event.", code: "not_found", status: :not_found) unless delivery_lookup
          unless delivery_lookup.roster_participant_ticket_id.present? && delivery_lookup.order_id.present?
            raise Error.new("Delivery is not linked to a roster participant ticket.", code: "not_roster_delivery")
          end

          locked_order = Order.lock("FOR UPDATE").find_by!(id: delivery_lookup.order_id, event_id: locked_event.id)
          locked_ticket = Ticket.lock("FOR UPDATE").find_by!(id: delivery_lookup.ticket_id, order_id: locked_order.id)
          pt_lookup = RosterParticipantTicket.find(delivery_lookup.roster_participant_ticket_id)
          locked_participant = if pt_lookup.roster_participant_id.present?
            RosterParticipant.lock("FOR UPDATE").find_by(id: pt_lookup.roster_participant_id)
          end
          locked_pt = RosterParticipantTicket.lock("FOR UPDATE").find(pt_lookup.id)
          # Same related-delivery set as RecipientCorrector, locked in ID order.
          related_deliveries = CredentialExposure.lock_related_deliveries!(
            order: locked_order, participant_ticket: locked_pt, include_ids: [delivery_lookup.id]
          )
          old_delivery = related_deliveries.find { |d| d.id == delivery_lookup.id }
          sibling_deliveries = related_deliveries.reject { |d| d.id == old_delivery.id }

          if locked_pt.erased? || locked_participant&.erased?
            raise Error.new("Participant roster record was erased; replacement mail cannot be authorized.", code: "participant_erased")
          end
          if locked_pt.voided? || locked_order.cancelled? || locked_order.refunded? || locked_order.expired?
            raise Error.new("Participant ticket or order is voided/cancelled.", code: "ticket_voided")
          end
          if locked_pt.no_email? || locked_order.roster_no_email?
            raise Error.new("Participant is marked no-email.", code: "no_email_participant")
          end
          unless locked_pt.confirmation_released?
            raise Error.new("Roster order confirmation has not been released.", code: "confirmation_not_released")
          end
          if old_delivery.active_send_lease?(now)
            raise Error.new("Previous delivery is currently in flight.", code: "delivery_in_flight", status: :conflict)
          end
          if sibling_deliveries.any? { |d| !CredentialExposure.holder_notice?(d) && d.active_send_lease?(now) }
            raise Error.new(
              "Another credential email for this order is in flight; wait for its send lease to settle.",
              code: "delivery_in_flight",
              status: :conflict
            )
          end
          if old_delivery.unconfirmed_provider_result?
            raise Error.new(
              "Previous delivery has an unconfirmed provider outcome; replay or reconcile it before authorizing a replacement.",
              code: "reconciliation_required",
              status: :conflict
            )
          end
          if old_delivery.superseded? || MessageDelivery.exists?(supersedes_message_delivery_id: old_delivery.id)
            raise Error.new("A replacement has already been authorized for this delivery.", code: "already_replaced", status: :conflict)
          end
          if locked_pt.active_message_delivery_id.present? && locked_pt.active_message_delivery_id != old_delivery.id
            raise Error.new("Only the active delivery for this participant ticket can be replaced.", code: "stale_delivery", status: :conflict)
          end

          provider_exposed = old_delivery.provider_id.present? ||
            old_delivery.sent? || old_delivery.delivered? || old_delivery.delayed? ||
            old_delivery.bounced? || old_delivery.complained?
          target_email = cleaned_email || locked_order.buyer_email.to_s.strip.downcase
          if MessageDelivery.placeholder_email?(target_email)
            raise Error.new("A valid deliverable recipient email address is required.", code: "invalid_email")
          end

          # Any credential email (including resends and recovery links) that
          # reached another address since the last rotation forces rotation.
          should_rotate = rotate_credentials == true || rotate_credentials.to_s == "true" ||
            (provider_exposed && target_email != old_delivery.recipient.to_s.strip.downcase) ||
            CredentialExposure.exposed_elsewhere?(related_deliveries, recipient: target_email, ticket: locked_ticket)

          eligible_for_replacement =
            old_delivery.failed? || old_delivery.bounced? || old_delivery.suppressed? || old_delivery.cancelled? ||
            (provider_exposed && (should_rotate || old_delivery.reconciled_at.present?))
          unless eligible_for_replacement
            raise Error.new(
              "Previous delivery is not eligible for replacement in its current state (#{old_delivery.status}).",
              code: "replacement_ineligible"
            )
          end

          previous_email = locked_order.buyer_email.to_s.strip.downcase
          if target_email != previous_email
            if locked_order.user_id.present?
              raise Error.new("Order has already been claimed by an account; recipient cannot be changed here.", code: "order_claimed", status: :conflict)
            end
            locked_order.update!(buyer_email: target_email)
            ticket_updates = {}
            ticket_updates[:attendee_email] = target_email if locked_ticket.attendee_email.blank? || locked_ticket.attendee_email.casecmp?(previous_email)
            if locked_ticket.holder_user_id.nil? && (locked_ticket.holder_email.blank? || locked_ticket.holder_email.casecmp?(previous_email))
              ticket_updates[:holder_email] = target_email
            end
            locked_ticket.update!(ticket_updates) if ticket_updates.any?
            if locked_participant
              locked_participant.update!(contact_email: target_email, contact_hold_state: "present", contact_hold_digest: nil)
            end
          end

          if should_rotate
            rotate_credentials_locked!(
              event: locked_event,
              order: locked_order,
              ticket: locked_ticket,
              actor: actor,
              correction_reference: ref,
              request: request
            )
            rotated_ticket_id = locked_ticket.id
          elsif locked_order.user_id.nil? && locked_order.guest_access_revoked_at.nil?
            GuestOrderAccess.issue!(locked_order)
          end

          supersede_attrs = {
            superseded_at: now,
            superseded_reason: should_rotate ? "replacement_authorized_with_rotation" : "replacement_authorized",
            correction_reference: ref,
            send_lease_token: nil,
            send_lease_expires_at: nil
          }
          if old_delivery.provider_id.blank? && %w[queued failed].include?(old_delivery.status)
            supersede_attrs[:status] = :cancelled
            supersede_attrs[:last_error] = "Superseded by authorized replacement"
          end
          old_delivery.update!(supersede_attrs)

          privacy_suppressed = PrivacyEmailSuppression.for?(target_email)
          metadata = {
            "roster_release" => true,
            "roster_participant_ticket_id" => locked_pt.id,
            "correction_reference" => ref,
            "supersedes_message_delivery_id" => old_delivery.id,
            "credentials_rotated" => should_rotate
          }
          digest_source = ["order_confirmation", target_email, locked_order.cache_key_with_version,
            locked_ticket.id, locked_event.cache_key_with_version, metadata.to_json].join("|")

          replacement = MessageDelivery.create!(
            order: locked_order,
            ticket: locked_ticket,
            event: locked_event,
            roster_participant_ticket: locked_pt,
            supersedes_message_delivery: old_delivery,
            requested_by: actor,
            channel: "email",
            template: "order_confirmation",
            delivery_lane: "bulk_transactional",
            recipient: privacy_suppressed ? "deleted@privacy.invalid" : target_email,
            provider: EmailService.default_delivery_provider,
            payload_digest: Digest::SHA256.hexdigest(digest_source),
            idempotency_key: "order-confirmation/#{locked_order.id}/replacement/#{old_delivery.id}",
            release_reference: locked_pt.confirmation_release_reference,
            correction_reference: ref,
            metadata: privacy_suppressed ? {} : metadata,
            status: privacy_suppressed ? :suppressed : :queued,
            suppressed_at: privacy_suppressed ? now : nil,
            last_error: privacy_suppressed ? "Privacy deletion suppression" : nil
          )

          locked_pt.update!(
            active_message_delivery_id: replacement.id,
            last_corrected_at: now,
            last_corrected_by_id: actor.id,
            last_correction_reference: ref
          )

          AuditLogger.record!(
            action: "roster_mail.replacement_authorized",
            auditable: replacement,
            organization: locked_org,
            event: locked_event,
            actor: actor,
            request: request,
            metadata: {
              roster_participant_ticket_id: locked_pt.id,
              previous_delivery_id: old_delivery.id,
              replacement_delivery_id: replacement.id,
              credentials_rotated: should_rotate,
              manifest_generation: locked_event.reload.admission_manifest_generation,
              correction_reference: ref,
              reason: reason.to_s.strip.first(250).presence
            }.compact
          )

          replacement_to_enqueue = replacement if replacement.queued?
          result = ReplacementResult.new(
            previous_delivery_id: old_delivery.id,
            replacement_delivery_id: replacement.id,
            recipient: replacement.recipient,
            credentials_rotated: should_rotate,
            manifest_generation: locked_event.admission_manifest_generation,
            correction_reference: ref,
            scheduled_at: nil
          )
        end

        Wallet::PassSync.tickets_changed([rotated_ticket_id]) if rotated_ticket_id
        if replacement_to_enqueue
          scheduled_at = MailPacer.enqueue!(replacement_to_enqueue)
          result = ReplacementResult.new(
            previous_delivery_id: result.previous_delivery_id,
            replacement_delivery_id: result.replacement_delivery_id,
            recipient: result.recipient,
            credentials_rotated: result.credentials_rotated,
            manifest_generation: result.manifest_generation,
            correction_reference: result.correction_reference,
            scheduled_at: scheduled_at
          )
        end

        result
      rescue ActiveRecord::RecordNotUnique
        raise Error.new("A replacement has already been authorized for this delivery.", code: "already_replaced", status: :conflict)
      end

      private

      def ensure_feature_enabled!
        return if Config.mail_release_enabled?

        raise Config::FeatureDisabledError,
          "Roster confirmation mail release is disabled in this environment (ROSTER_IMPORT_MAIL_RELEASE_ENABLED=true required)."
      end

      def ensure_authorized!(actor:, organization:, event:)
        return if Authorization.can_issue?(user: actor, organization: organization, event: event)

        raise Error.new(
          "Only the organization owner or an event-authorized manager can reconcile roster deliveries.",
          code: "forbidden",
          status: :forbidden
        )
      end

      def validate_email!(raw)
        if raw.to_s.match?(RecipientCorrector::CONTROL_CHAR_REGEX)
          raise Error.new("Recipient email contains invalid control characters.", code: "invalid_email")
        end

        normalized = raw.to_s.strip.downcase
        if normalized.blank? || normalized.bytesize > RecipientCorrector::MAX_EMAIL_LENGTH ||
            !URI::MailTo::EMAIL_REGEXP.match?(normalized) ||
            MessageDelivery.placeholder_email?(normalized)
          raise Error.new("A valid deliverable recipient email address is required.", code: "invalid_email")
        end

        normalized
      end

      def rotate_credentials_locked!(event:, order:, ticket:, actor:, correction_reference:, request:)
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

      # Acceptance can only be recorded for an attempt that reached (or may have
      # reached) the provider. Claim counters are not evidence: a send that
      # failed before provider I/O keeps attempts and provider_attempted_at but
      # clears the unknown marker, which a genuine timeout keeps.
      def provider_attempt_evidence?(delivery)
        delivery.provider_id.present? || delivery.unconfirmed_provider_result? ||
          delivery.sent? || delivery.delivered? || delivery.delayed? ||
          delivery.bounced? || delivery.complained?
      end

      def replay_window_expires_at(delivery)
        anchor = delivery.provider_attempted_at || delivery.created_at
        anchor && anchor + MessageDelivery::PROVIDER_REPLAY_WINDOW
      end

      # Non-reserving estimate of the next paced slot (shared slot or active 429
      # cooldown). The worker still rechecks expiry for delays after enqueue.
      def next_paced_slot_estimate(now)
        [now, EmailRateSlot.peek_available_at, EmailRateSlot.peek_backoff_until].compact.max
      end

      def normalize_reference(raw)
        cleaned = raw.to_s.strip.gsub(/[^a-zA-Z0-9._:\/-]/, "")
        cleaned.present? ? cleaned.first(MAX_REFERENCE_LENGTH) : "roster-reconcile/#{SecureRandom.uuid}"
      end
    end
  end
end

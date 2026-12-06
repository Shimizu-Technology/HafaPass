# frozen_string_literal: true

require "digest"
require "securerandom"

module RosterImports
  # Explicitly releases held roster confirmation emails into the paced bulk
  # transactional lane. Never runs automatically during issuance; live release
  # requires ROSTER_IMPORT_MAIL_RELEASE_ENABLED=true and explicit org owner or
  # event-authorized manager authority (allow_platform_admin: false).
  class MailReleaser
    class Error < StandardError
      attr_reader :code, :status

      def initialize(message, code: "roster_mail_release_error", status: :unprocessable_entity)
        super(message)
        @code = code
        @status = status
      end
    end

    DEFAULT_BATCH_LIMIT = 100
    MAX_BATCH_LIMIT = 500
    MAX_REFERENCE_LENGTH = 128
    ROSTER_CONFIRMATION_TEMPLATES = (MessageDelivery::TICKET_EMAIL_TEMPLATES + %w[ticket_delivery]).freeze
    # Templates addressed to the order's buyer (ticket_delivery keeps its
    # attendee-recipient contract and is not compared against buyer_email).
    BUYER_RECIPIENT_TEMPLATES = MessageDelivery::TICKET_EMAIL_TEMPLATES

    ItemResult = Data.define(:participant_ticket_id, :order_id, :outcome, :delivery_id, :scheduled_at, :reason_code)
    Result = Data.define(:release_reference, :released_count, :already_released_count, :skipped_count,
      :rejected_count, :items)

    def self.call(**)
      new(**).call
    end

    # Shared non-locking check used by MessageDeliveryJob (prepare & dispatch
    # gates) and RuntimeRecoveryJob so rendering and recovery NEVER acquire an
    # order lock under the delivery lock (docs/LOCKING.md).
    #
    # Strictly scoped to roster confirmation/ticket deliveries (the paced bulk
    # confirmation lane and direct confirmation/resend templates on roster
    # orders). Non-confirmation mail (order recovery, event change/cancellation
    # notices, event reminders, refund notices) is NOT subject to roster
    # confirmation supersession or event-end confirmation mail expiry.
    def self.delivery_ineligibility_reason(delivery, at: Time.current)
      return nil unless delivery

      if delivery.superseded?
        return "Delivery was superseded (#{delivery.superseded_reason || 'replaced'})"
      end

      roster_confirmation_lane = delivery.roster_participant_ticket_id.present? || delivery.bulk_transactional?
      order = delivery.order || delivery.ticket&.order
      roster_confirmation_template = order&.roster_order? && ROSTER_CONFIRMATION_TEMPLATES.include?(delivery.template)
      return nil unless roster_confirmation_lane || roster_confirmation_template

      pt = delivery.roster_participant_ticket || order&.roster_participant_ticket
      return "Roster participant ticket is missing" if pt.nil?
      return "Roster participant was erased" if pt.erased?
      return "Roster participant ticket was voided" if pt.voided? || order&.cancelled?
      return "Roster participant is marked no-email" if pt.no_email?
      return "Roster order confirmation is currently held" unless pt.confirmation_released?

      if roster_confirmation_lane && pt.active_message_delivery_id.present? && pt.active_message_delivery_id != delivery.id
        return "Delivery was superseded by a newer confirmation"
      end

      # A pending resend queued before a recipient correction still carries the
      # old address while rendering the order's current access; never send it.
      if order && BUYER_RECIPIENT_TEMPLATES.include?(delivery.template) &&
          delivery.recipient.to_s.strip.downcase != order.buyer_email.to_s.strip.downcase
        return "Recipient was corrected after this confirmation was queued"
      end

      # Organizer reconciliation (not_sent, or rotate_only on an uncertain
      # attempt) settles the original: it may not be replayed or recovered,
      # only replaced through explicit replacement authorization.
      if delivery.reconciled_at.present? && delivery.provider_id.blank? && (delivery.queued? || delivery.failed?)
        return "Delivery was reconciled; authorize a replacement instead of resending it"
      end

      event = delivery.event || order&.event
      if event
        return "Event is cancelled or archived" if event.cancelled? || event.archived?
        return "Event ended; roster confirmation mail expired" if Config.mail_expired?(event: event, at: at)
      end

      nil
    end

    def self.delivery_recoverable?(delivery, at: Time.current)
      delivery_ineligibility_reason(delivery, at: at).nil?
    end

    def initialize(organization:, event:, actor:, participant_ticket_ids: nil, order_ids: nil,
      release_all_held: false, limit: DEFAULT_BATCH_LIMIT, release_reference: nil, request: nil, at: nil)
      @organization = organization
      @event = event
      @actor = actor
      @participant_ticket_ids = normalize_id_list(participant_ticket_ids)
      @order_ids = normalize_id_list(order_ids)
      @release_all_held = release_all_held == true || release_all_held.to_s == "true"
      @limit = normalize_limit(limit)
      @release_reference = normalize_reference(release_reference)
      @request = request
      @at = at
    end

    def call
      ensure_feature_enabled!
      ensure_authorized!
      ensure_targets_specified!

      now = at || Time.current
      ensure_event_eligible!(event, now: now)

      targets = resolve_targets
      explicit_target = participant_ticket_ids.any? || order_ids.any?
      prevalidate_explicit_targets!(targets) if explicit_target

      items = []
      to_enqueue = []
      attempted_enqueue_ids = {}
      released_count = 0
      already_released_count = 0
      skipped_count = 0
      rejected_count = 0

      begin
        targets.each do |target|
          begin
            item_result, delivery_to_enqueue = release_one!(target, explicit_target: explicit_target)
          rescue Error => e
            # Nothing committed yet: keep the all-or-nothing rejection. Once an
            # earlier item has committed, report it alongside the rejection so
            # the organizer can see what was released and will send.
            raise if released_count.zero? || e.code == "forbidden"

            items << ItemResult.new(
              participant_ticket_id: target.id, order_id: target.order_id,
              outcome: "rejected", delivery_id: nil, scheduled_at: nil, reason_code: e.code
            )
            rejected_count += 1
            next
          end
          items << item_result
          case item_result.outcome
          when "released"
            released_count += 1
            to_enqueue << [item_result, delivery_to_enqueue] if delivery_to_enqueue
          when "already_released"
            already_released_count += 1
          else
            skipped_count += 1
          end
        end

        # Enqueue strictly after transaction commits so workers always observe
        # committed confirmation_state="released" and GuestOrderAccess window.
        scheduled_items = items.dup
        to_enqueue.each do |item_result, delivery|
          attempted_enqueue_ids[delivery.id] = true
          scheduled_at = MailPacer.enqueue!(delivery)
          idx = scheduled_items.index(item_result)
          if idx
            scheduled_items[idx] = ItemResult.new(
              participant_ticket_id: item_result.participant_ticket_id,
              order_id: item_result.order_id,
              outcome: item_result.outcome,
              delivery_id: item_result.delivery_id,
              scheduled_at: scheduled_at,
              reason_code: item_result.reason_code
            )
          end
        end

        Result.new(
          release_reference: release_reference,
          released_count: released_count,
          already_released_count: already_released_count,
          skipped_count: skipped_count,
          rejected_count: rejected_count,
          items: scheduled_items
        )
      ensure
        # If an unexpected error interrupts the loop mid-batch after earlier items
        # committed, best-effort enqueue those committed deliveries so they are not
        # stranded waiting for RuntimeRecoveryJob (unless the kill switch is OFF).
        if Config.mail_release_enabled?
          to_enqueue.each do |_item_result, delivery|
            next if attempted_enqueue_ids[delivery.id]

            attempted_enqueue_ids[delivery.id] = true
            begin
              MailPacer.enqueue!(delivery)
            rescue StandardError => enqueue_error
              Rails.logger.error(
                "[RosterMailReleaser] Failed best-effort enqueue for committed delivery #{delivery.id}: " \
                "#{enqueue_error.class}: #{enqueue_error.message}"
              )
            end
          end
        end
      end
    end

    private

    attr_reader :organization, :event, :actor, :participant_ticket_ids, :order_ids,
      :release_all_held, :limit, :release_reference, :request, :at

    def ensure_feature_enabled!
      return if Config.mail_release_enabled?

      raise Config::FeatureDisabledError,
        "Roster confirmation mail release is disabled in this environment (ROSTER_IMPORT_MAIL_RELEASE_ENABLED=true required)."
    end

    def ensure_authorized!(org = organization, evt = event)
      return if Authorization.can_issue?(user: actor, organization: org, event: evt)

      raise Error.new(
        "Only the organization owner or an event-authorized manager can release roster confirmation mail.",
        code: "forbidden",
        status: :forbidden
      )
    end

    def ensure_targets_specified!
      return if participant_ticket_ids.any? || order_ids.any? || release_all_held

      raise Error.new(
        "Specify participant_ticket_ids, order_ids, or release_all_held=true to release roster confirmation mail.",
        code: "targets_required",
        status: :unprocessable_entity
      )
    end

    def ensure_event_eligible!(evt, now:)
      if evt.cancelled? || evt.archived?
        raise Error.new(
          "Cannot release roster confirmation mail for a cancelled or archived event.",
          code: "event_unavailable",
          status: :unprocessable_entity
        )
      end

      if Config.mail_expired?(event: evt, at: now)
        raise Error.new(
          "Event has ended; roster confirmation mail release eligibility is closed.",
          code: "event_mail_expired",
          status: :unprocessable_entity
        )
      end
    end

    def resolve_targets
      scope = RosterParticipantTicket.where(organization_id: organization.id, event_id: event.id)
      if participant_ticket_ids.any?
        if participant_ticket_ids.size > MAX_BATCH_LIMIT
          raise Error.new(
            "Cannot release more than #{MAX_BATCH_LIMIT} participant tickets in a single request.",
            code: "batch_too_large",
            status: :unprocessable_entity
          )
        end
        records = scope.includes(:order, :roster_participant).where(id: participant_ticket_ids).order(:order_id, :id).to_a
        if records.size != participant_ticket_ids.size
          raise Error.new("One or more participant tickets were not found for this event.", code: "not_found", status: :not_found)
        end
        records
      elsif order_ids.any?
        if order_ids.size > MAX_BATCH_LIMIT
          raise Error.new(
            "Cannot release more than #{MAX_BATCH_LIMIT} roster orders in a single request.",
            code: "batch_too_large",
            status: :unprocessable_entity
          )
        end
        records = scope.includes(:order, :roster_participant).where(order_id: order_ids).order(:order_id, :id).to_a
        if records.size != order_ids.size
          raise Error.new("One or more roster orders were not found for this event.", code: "not_found", status: :not_found)
        end
        records
      else
        scope.where(status: "active", confirmation_state: "held").order(:order_id, :id).limit(limit).to_a
      end
    end

    def prevalidate_explicit_targets!(targets)
      targets.each do |target|
        ineligibility = target_ineligibility(
          pt: target,
          order: target.order,
          participant: target.roster_participant
        )
        next unless ineligibility

        raise Error.new(ineligibility[:message], code: ineligibility[:code], status: :unprocessable_entity)
      end
    end

    def target_ineligibility(pt:, order:, participant:)
      if pt.erased? || participant&.erased?
        return {
          code: "participant_erased",
          message: "Participant roster record was erased; confirmation mail cannot be released."
        }
      end

      if pt.voided? || order.nil? || order.cancelled? || order.refunded? || order.expired?
        return {
          code: "ticket_voided",
          message: "Participant ticket or order is voided/cancelled; confirmation mail cannot be released."
        }
      end

      if pt.no_email? || order.roster_no_email? || MessageDelivery.placeholder_email?(order.buyer_email)
        return {
          code: "no_email_participant",
          message: "Participant is marked no-email; ticket remains valid at the door without confirmation mail."
        }
      end

      nil
    end

    def release_one!(target, explicit_target:)
      delivery_to_enqueue = nil
      item_result = nil

      # Lock order (docs/LOCKING.md):
      # Actor (rank 0) -> Organization (rank 1) -> Event (rank 2) -> Order (rank 3)
      # -> RosterParticipant (if present) -> RosterParticipantTicket -> MessageDelivery.
      ActiveRecord::Base.transaction do
        User.lock("FOR NO KEY UPDATE").find(actor.id)
        locked_org = Organization.lock("FOR NO KEY UPDATE").find(organization.id)
        locked_event = Event.lock("FOR NO KEY UPDATE").find_by!(id: event.id, organization_id: locked_org.id)

        ensure_feature_enabled!
        ensure_authorized!(locked_org, locked_event)
        now = at || Time.current
        ensure_event_eligible!(locked_event, now: now)

        locked_order = Order.lock("FOR UPDATE").find_by!(id: target.order_id, event_id: locked_event.id)
        locked_participant = if target.roster_participant_id.present?
          RosterParticipant.lock("FOR UPDATE").find_by(id: target.roster_participant_id)
        end
        locked_pt = RosterParticipantTicket.lock("FOR UPDATE").find(target.id)
        # The order lock wait can cross event end; recheck with the current time
        # before issuing access or writing release state.
        now = at || Time.current
        ensure_event_eligible!(locked_event, now: now)

        if (ineligibility = target_ineligibility(pt: locked_pt, order: locked_order, participant: locked_participant))
          if explicit_target
            raise Error.new(
              ineligibility[:message],
              code: ineligibility[:code],
              status: :unprocessable_entity
            )
          end
          item_result = ItemResult.new(
            participant_ticket_id: locked_pt.id, order_id: locked_order.id,
            outcome: "skipped", delivery_id: nil, scheduled_at: nil, reason_code: ineligibility[:code]
          )
          next
        end

        idempotency_key = "order-confirmation/#{locked_order.id}"
        existing_delivery = locked_pt.active_message_delivery ||
          MessageDelivery.find_by(idempotency_key: idempotency_key)

        if locked_pt.confirmation_released? && existing_delivery.present?
          item_result = ItemResult.new(
            participant_ticket_id: locked_pt.id, order_id: locked_order.id,
            outcome: "already_released", delivery_id: existing_delivery.id,
            scheduled_at: nil, reason_code: nil
          )
          next
        end

        # Issue guest order access UNDER the already-held order lock so
        # MessageDeliveryJob rendering later takes ZERO order locks.
        if locked_order.user_id.nil? && locked_order.guest_access_revoked_at.nil?
          GuestOrderAccess.issue!(locked_order)
        end

        normalized_email = locked_order.buyer_email.to_s.strip.downcase
        privacy_suppressed = PrivacyEmailSuppression.for?(normalized_email)
        metadata = {
          "roster_release" => true,
          "roster_participant_ticket_id" => locked_pt.id,
          "release_reference" => release_reference
        }
        digest_source = ["order_confirmation", normalized_email, locked_order.cache_key_with_version,
          locked_pt.ticket_id, locked_event.cache_key_with_version, metadata.to_json].join("|")

        delivery = MessageDelivery.find_or_create_by!(idempotency_key: idempotency_key) do |row|
          row.assign_attributes(
            order: locked_order,
            ticket_id: locked_pt.ticket_id,
            event: locked_event,
            roster_participant_ticket: locked_pt,
            requested_by: actor,
            channel: "email",
            template: "order_confirmation",
            delivery_lane: "bulk_transactional",
            recipient: privacy_suppressed ? "deleted@privacy.invalid" : normalized_email,
            provider: EmailService.default_delivery_provider,
            payload_digest: Digest::SHA256.hexdigest(digest_source),
            release_reference: release_reference,
            metadata: privacy_suppressed ? {} : metadata,
            status: privacy_suppressed ? :suppressed : :queued,
            suppressed_at: privacy_suppressed ? now : nil,
            last_error: privacy_suppressed ? "Privacy deletion suppression" : nil
          )
        end

        newly_released = !locked_pt.confirmation_released?
        locked_pt.update!(
          confirmation_state: "released",
          confirmation_released_at: locked_pt.confirmation_released_at || now,
          confirmation_released_by_id: locked_pt.confirmation_released_by_id || actor.id,
          confirmation_release_reference: locked_pt.confirmation_release_reference || release_reference,
          active_message_delivery_id: delivery.id
        )

        AuditLogger.record!(
          action: "roster_mail.released",
          auditable: locked_order,
          organization: locked_org,
          event: locked_event,
          actor: actor,
          request: request,
          deduplication_key: "roster-mail-release/#{locked_pt.id}/#{delivery.id}",
          metadata: {
            roster_participant_ticket_id: locked_pt.id,
            message_delivery_id: delivery.id,
            delivery_lane: delivery.delivery_lane,
            release_reference: release_reference,
            suppressed: delivery.suppressed?
          }
        )

        delivery_to_enqueue = delivery if newly_released && delivery.queued?
        item_result = ItemResult.new(
          participant_ticket_id: locked_pt.id,
          order_id: locked_order.id,
          outcome: newly_released ? "released" : "already_released",
          delivery_id: delivery.id,
          scheduled_at: nil,
          reason_code: delivery.suppressed? ? "privacy_suppressed" : nil
        )
      end

      [item_result, delivery_to_enqueue]
    end

    def normalize_id_list(values)
      Array(values).filter_map { |v| Integer(v.to_s.strip, 10, exception: false) }.select(&:positive?).uniq
    end

    def normalize_limit(raw)
      parsed = Integer(raw.to_s.strip, 10, exception: false) || DEFAULT_BATCH_LIMIT
      parsed.clamp(1, MAX_BATCH_LIMIT)
    end

    def normalize_reference(raw)
      cleaned = raw.to_s.strip.gsub(/[^a-zA-Z0-9._:\/-]/, "")
      cleaned.present? ? cleaned.first(MAX_REFERENCE_LENGTH) : "roster-release/#{SecureRandom.uuid}"
    end
  end
end

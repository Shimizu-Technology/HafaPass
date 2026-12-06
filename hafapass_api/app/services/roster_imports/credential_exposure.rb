# frozen_string_literal: true

module RosterImports
  # Shared credential-exposure rules for recipient correction and replacement
  # authorization: every email that carried this order's guest link or ticket
  # credentials (confirmations, resends, pre-event ticket reminders, guest
  # order recovery — including a multi-order recovery list that linked this
  # order — and buyer event-change notices) counts toward rotation.
  # Holder-only event-change notices link to /my-tickets without
  # #guest_token= and do not expose order credentials.
  module CredentialExposure
    CREDENTIAL_TEMPLATES = (
      MessageDelivery::TICKET_EMAIL_TEMPLATES + %w[order_recovery event_change pass_event_change ticket_reminder]
    ).freeze

    module_function

    # Locks the related deliveries FOR UPDATE in ID order. Callers hold the
    # order, ticket and participant ticket locks first (docs/LOCKING.md).
    def lock_related_deliveries!(order:, participant_ticket:, include_ids: [])
      own = MessageDelivery.where(order_id: order.id)
        .where("template IN (?) OR roster_participant_ticket_id = ? OR id IN (?)",
          CREDENTIAL_TEMPLATES, participant_ticket.id, include_ids.compact.presence || [0])
      linked_recoveries = MessageDelivery.where(template: "order_recovery")
        .where("metadata -> 'order_ids' @> ?::jsonb", [order.id].to_json)
      own.or(linked_recoveries).order(:id).lock("FOR UPDATE").to_a
    end

    # Credentials sent anywhere other than the given recipient since the last
    # roster rotation must be rotated; an unknown attempt may have been accepted.
    def exposed_elsewhere?(deliveries, recipient:, ticket:)
      rotated_at = AuditLog.where(action: "ticket.scan_credential_rotated", auditable_type: "Ticket", auditable_id: ticket.id)
        .where("metadata ? 'correction_reference'")
        .maximum(:occurred_at)
      deliveries.any? do |delivery|
        next false if holder_notice?(delivery)
        next false unless provider_exposed?(delivery)
        next false if delivery.recipient.to_s.strip.downcase == recipient

        exposed_at = delivery.provider_attempted_at || delivery.sent_at || delivery.created_at
        rotated_at.nil? || exposed_at >= rotated_at
      end
    end

    def holder_notice?(delivery)
      audience = delivery.metadata.is_a?(Hash) ? delivery.metadata["audience"] : nil
      (delivery.template == "event_change" && audience == "holder") ||
        (delivery.template == "pass_event_change" && audience == "pass_holder")
    end

    def provider_exposed?(delivery)
      delivery.provider_id.present? ||
        delivery.sent? || delivery.delivered? || delivery.delayed? ||
        delivery.bounced? || delivery.complained? || delivery.unconfirmed_provider_result?
    end
  end
end

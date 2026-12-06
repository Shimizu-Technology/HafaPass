# frozen_string_literal: true

module TicketReminders
  module Eligibility
    ENV_FLAG = "EVENT_TICKET_REMINDER_EMAILS_ENABLED"
    TEMPLATE = "ticket_reminder"
    WINDOW_MIN = 24.hours
    WINDOW_MAX = 48.hours
    ELIGIBLE_ORDER_STATUSES = [
      Order.statuses.fetch("completed"),
      Order.statuses.fetch("partially_refunded")
    ].freeze

    module_function

    # Strictly OFF by default in every environment. Only the exact string "true"
    # enables pre-event transactional ticket reminder scheduling and dispatch.
    def enabled?(env: ENV)
      env[ENV_FLAG] == "true"
    end

    def event_date_key(event)
      zone = event.timezone.presence || "Pacific/Guam"
      event.starts_at.in_time_zone(zone).to_date.iso8601
    end

    def idempotency_key(order:, event:)
      "ticket-reminder/#{order.id}/#{event.id}/#{event_date_key(event)}"
    end

    def event_in_window?(event, at: Time.current)
      return false unless event&.published? && event.starts_at.present?
      return false if event.ends_at.present? && event.ends_at <= at

      event.starts_at >= at + WINDOW_MIN && event.starts_at <= at + WINDOW_MAX
    end

    def event_still_upcoming?(event, scheduled_starts_at: nil, at: Time.current)
      return false unless event&.published? && event.starts_at.present?
      return false if event.starts_at <= at
      return false if event.ends_at.present? && event.ends_at <= at

      if scheduled_starts_at.present?
        scheduled = Time.iso8601(scheduled_starts_at.to_s)
        zone = event.timezone.presence || "Pacific/Guam"
        return false if scheduled.in_time_zone(zone).to_date != event.starts_at.in_time_zone(zone).to_date
      end

      true
    rescue ArgumentError
      false
    end

    def eligible_tickets(order, event:, tickets: nil, payment_mode: nil)
      return [] unless order && event

      candidates = if tickets.nil?
        event.tickets.scannable
          .where(order_id: order.id, status: :issued)
          .includes(:ticket_type, :inventory_retention, :pending_refund_tickets,
            parent_ticket: [:inventory_retention, :pending_refund_tickets])
          .order(:id)
          .to_a
      else
        tickets
      end

      candidates.select do |ticket|
        ticket.issued? &&
          !ticket.pass_parent? &&
          !ticket.transferred_away_from?(order) &&
          ticket.admission_allowed?(payment_mode: payment_mode)
      end
    end

    # Shared non-locking check used by SendTicketRemindersJob, EmailService,
    # and MessageDeliveryJob (prepare + dispatch gates) so delivery locks NEVER
    # acquire order or event locks (docs/LOCKING.md).
    def order_ineligibility_reason(order, event:, recipient: nil, tickets: nil, payment_mode: nil,
      at: Time.current, require_window: false, scheduled_starts_at: nil)
      return "Event is missing" unless event
      if require_window
        return "Event is outside the 24-48h pre-event reminder window" unless event_in_window?(event, at: at)
      elsif !event_still_upcoming?(event, scheduled_starts_at: scheduled_starts_at, at: at)
        return "Event is no longer upcoming or active for this reminder"
      end

      return "Order is missing" unless order
      return "Order is not completed" unless order.completed? || order.partially_refunded?
      return "Order was never fulfilled" if order.never_fulfilled?
      return "Order was anonymized" if order.retention_anonymized_at.present?
      return "Order ticket access is blocked" if order.ticket_access_blocked?

      if order.roster_order?
        return "Roster participant is marked no-email" if order.roster_no_email?
        return "Roster order confirmation is currently held" if order.roster_confirmation_held?

        participant_ticket = order.roster_participant_ticket
        return "Roster participant ticket is not active" unless participant_ticket&.active_status?
      end

      buyer_email = order.buyer_email.to_s.strip.downcase
      return "Buyer email is missing or invalid" if buyer_email.blank? || !buyer_email.match?(URI::MailTo::EMAIL_REGEXP)
      return "Buyer email is a reserved placeholder" if MessageDelivery.placeholder_email?(buyer_email)

      if recipient.present? && recipient.to_s.strip.downcase != buyer_email
        return "Recipient no longer matches the order buyer email"
      end

      active_tickets = eligible_tickets(order, event: event, tickets: tickets, payment_mode: payment_mode)
      return "Order has no active tickets for this event" if active_tickets.empty?

      nil
    end

    def delivery_ineligibility_reason(delivery, at: Time.current)
      return nil unless delivery&.template == TEMPLATE

      order_ineligibility_reason(
        delivery.order,
        event: delivery.event,
        recipient: delivery.recipient,
        at: at,
        require_window: false,
        scheduled_starts_at: delivery.metadata.to_h["event_starts_at"]
      )
    end

    def suppressed_emails(emails)
      normalized = emails.map { |email| email.to_s.strip.downcase }.reject(&:blank?).uniq
      return Set.new if normalized.empty?

      suppressed = Set.new
      normalized.each_slice(1000) do |slice|
        blocked, _complained = MessageDelivery.recipient_block_history(
          MessageDelivery.where("LOWER(recipient) IN (?)", slice)
        )
        suppressed.merge(blocked.distinct.pluck(Arel.sql("LOWER(recipient)")))

        privacy_digests = slice.index_by { |email| PrivacyEmailSuppression.digest(email) }
        PrivacyEmailSuppression.where(email_digest: privacy_digests.keys).pluck(:email_digest).each do |digest|
          suppressed << privacy_digests.fetch(digest)
        end
      end
      suppressed
    end
  end
end

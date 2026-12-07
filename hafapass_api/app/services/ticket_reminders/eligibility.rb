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
    ROSTER_CONFIRMATION_SENT_STATUSES = %w[sent delivered].freeze

    module_function

    # Strictly OFF by default in every environment. Only the exact string "true"
    # enables pre-event transactional ticket reminder scheduling and dispatch.
    def enabled?(env: ENV)
      env[ENV_FLAG] == "true"
    end

    def paused_for_delivery?(delivery, env: ENV)
      return false unless delivery&.template == TEMPLATE
      return true unless enabled?(env: env)

      delivery.order&.roster_order? == true && !RosterImports::Config.mail_release_enabled?(env: env)
    end

    def roster_confirmation_sent?(participant_ticket, buyer_email: nil)
      return false unless participant_ticket&.confirmation_released?

      delivery = participant_ticket.active_message_delivery
      return false unless delivery
      return false if delivery.superseded?
      return false unless ROSTER_CONFIRMATION_SENT_STATUSES.include?(delivery.status)

      if buyer_email.present? && delivery.recipient.to_s.strip.downcase != buyer_email.to_s.strip.downcase
        return false
      end

      true
    end

    def event_date_key(event)
      zone = event.timezone.presence || "Pacific/Guam"
      event.starts_at.in_time_zone(zone).to_date.iso8601
    end

    def idempotency_key(order: nil, order_id: order&.id, event:, date_key: nil)
      "ticket-reminder/#{order_id}/#{event.id}/#{date_key || event_date_key(event)}"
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
          .includes(:ticket_type, :event_seat, :inventory_retention, :pending_refund_tickets,
            parent_ticket: [:inventory_retention, :pending_refund_tickets])
          .order(:id)
          .to_a
      else
        tickets
      end
      return [] if candidates.empty?

      resolved_payment_mode = payment_mode
      if resolved_payment_mode.nil? && Rails.env.production? && order.total_cents.positive?
        resolved_payment_mode = SiteSetting.pick(:payment_mode) || "simulate"
      end

      candidates.select do |ticket|
        ticket.association(:order).target = order if ticket.order_id == order.id
        ticket.association(:event).target = event if ticket.event_id == event.id

        ticket.issued? &&
          !ticket.pass_parent? &&
          !ticket.transferred_away_from?(order) &&
          ticket.admission_allowed?(payment_mode: resolved_payment_mode)
      end
    end

    def order_level_ineligibility_reason(order, event:, recipient: nil, at: Time.current,
      require_window: false, scheduled_starts_at: nil)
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

      buyer_email = order.buyer_email.to_s.strip.downcase

      if order.roster_order?
        return "Roster participant is marked no-email" if order.roster_no_email?
        return "Roster order confirmation is currently held" if order.roster_confirmation_held?
        return "Roster confirmation mail release is disabled" unless RosterImports::Config.mail_release_enabled?

        participant_ticket = order.roster_participant_ticket
        return "Roster participant ticket is not active" unless participant_ticket&.active_status?
        unless roster_confirmation_sent?(participant_ticket, buyer_email: buyer_email)
          return "Roster order confirmation has not been sent"
        end
      end

      return "Buyer email is missing or invalid" if buyer_email.blank? || !buyer_email.match?(URI::MailTo::EMAIL_REGEXP)
      return "Buyer email is a reserved placeholder" if MessageDelivery.placeholder_email?(buyer_email)

      if recipient.present? && recipient.to_s.strip.downcase != buyer_email
        return "Recipient no longer matches the order buyer email"
      end

      nil
    end

    # Shared non-locking check used by SendTicketRemindersJob, EmailService,
    # and MessageDeliveryJob (prepare + dispatch gates) so delivery locks NEVER
    # acquire order or event locks (docs/LOCKING.md).
    def order_ineligibility_reason(order, event:, recipient: nil, tickets: nil, payment_mode: nil,
      at: Time.current, require_window: false, scheduled_starts_at: nil)
      reason = order_level_ineligibility_reason(
        order,
        event: event,
        recipient: recipient,
        at: at,
        require_window: require_window,
        scheduled_starts_at: scheduled_starts_at
      )
      return reason if reason.present?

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

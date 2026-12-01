# frozen_string_literal: true

module Waivers
  class SigningLinks
    class Error < StandardError; end
    class CooldownError < Error; end
    class NotEligibleError < Error; end

    class << self
      # Caller may already hold ticket/order/event locks (e.g. OrderLifecycle,
      # TicketTransfers::Manager). Reuses an active link for the ticket's current
      # holder_generation so repeated calls remain idempotent.
      def issue!(ticket:, recipient_email: nil, participant_name: nil, locale: nil, send_email: true, requested_by: nil, resend: false)
        target_email = recipient_email.to_s.strip.downcase.presence ||
          ticket.attendee_email.to_s.strip.downcase.presence ||
          ticket.order.buyer_email.to_s.strip.downcase
        raise NotEligibleError, "No recipient email is available for this waiver link" if target_email.blank?

        now = Time.current
        link = ticket.waiver_signing_links
          .where(holder_generation: ticket.waiver_generation, used_at: nil, revoked_at: nil)
          .order(:id).last

        if link&.expired?(at: now)
          link.revoke!(at: now)
          link = nil
        end

        if link.nil?
          link = ticket.waiver_signing_links.create!(
            order: ticket.order,
            event: ticket.event,
            holder_generation: ticket.waiver_generation,
            recipient_email: target_email,
            participant_name: participant_name.presence || ticket.attendee_name,
            locale: locale.presence || ticket.order.locale || AppLocale::DEFAULT,
            sent_at: send_email ? now : nil,
            expires_at: WaiverSigningLink.default_expires_at_for(ticket.event, now: now)
          )
        elsif send_email && link.sent_at.nil?
          link.update!(sent_at: now)
        end

        delivery = if send_email
          EmailService.send_waiver_sign_link_async(link, requested_by: requested_by, resend: resend)
        end
        { link: link, delivery: delivery }
      end

      def resend!(ticket:, actor:, recipient_email: nil, request: nil)
        result = nil
        ticket.with_entry_lock(actor: actor) do
          ticket.reload
          unless ticket.issued? || ticket.checked_in?
            raise NotEligibleError, "Only active tickets can receive a waiver link"
          end
          if ticket.order.cancelled? || ticket.order.refunded? || ticket.order.expired?
            raise NotEligibleError, "This order is no longer active"
          end

          status = Waivers::TicketStatus.for(ticket)
          unless status.waiver_required? && !status.waiver_signed?
            raise NotEligibleError, "This ticket has no pending waivers"
          end

          now = Time.current
          existing = ticket.waiver_signing_links
            .where(holder_generation: ticket.waiver_generation, used_at: nil, revoked_at: nil)
            .lock.order(:id).last
          if existing&.resend_cooldown_active?(at: now)
            raise CooldownError, "A waiver link was already sent recently. Wait two minutes before resending."
          end

          if existing && !existing.expired?(at: now)
            updates = { last_resent_at: now }
            if recipient_email.present?
              normalized = recipient_email.to_s.strip.downcase
              raise NotEligibleError, "Enter a valid recipient email" unless normalized.match?(URI::MailTo::EMAIL_REGEXP)

              updates[:recipient_email] = normalized
            end
            existing.update!(updates)
            delivery = EmailService.send_waiver_sign_link_async(existing, requested_by: actor, resend: true)
            link = existing
          else
            existing&.revoke!(at: now)
            issued = issue!(
              ticket: ticket,
              recipient_email: recipient_email,
              participant_name: ticket.attendee_name,
              locale: ticket.order.locale,
              send_email: true,
              requested_by: actor,
              resend: true
            )
            link = issued[:link]
            delivery = issued[:delivery]
            link.update!(last_resent_at: now)
          end

          AuditLogger.record!(
            action: "waiver.link_resent",
            auditable: link,
            actor: actor,
            organization: ticket.event.organization,
            event: ticket.event,
            metadata: { ticket_id: ticket.id, message_delivery_id: delivery&.id }.compact,
            request: request
          )
          result = { link: link, delivery: delivery }
        end
        result
      end
    end
  end
end

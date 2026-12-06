# frozen_string_literal: true

module Waivers
  class SigningLinks
    class Error < StandardError; end
    class CooldownError < Error; end
    class NotEligibleError < Error; end

    class << self
      # Caller ALREADY holds the transaction and parent/ticket locks (e.g.
      # OrderLifecycle, TicketTransfers::Manager, resend!, SendWaiverRemindersJob).
      # Never acquires with_entry_lock or upgrades any event lock.
      # Always targets the signing ticket (parent pass ticket for pass children)
      # and keys by (holder_generation, pass_admission_number) so family passes
      # get one link per admission and repeated calls remain idempotent.
      def issue!(ticket:, pass_admission_number: nil, recipient_email: nil, participant_name: nil, locale: nil, send_email: true, requested_by: nil, resend: false)
        target_ticket = Waivers::TicketStatus.signing_ticket_for(ticket)
        admission_number = Waivers::TicketStatus.admission_number_for(ticket, pass_admission_number: pass_admission_number)
        target_email = recipient_email.to_s.strip.downcase.presence ||
          target_ticket.attendee_email.to_s.strip.downcase.presence ||
          target_ticket.order.buyer_email.to_s.strip.downcase
        if target_email.blank? || MessageDelivery.placeholder_email?(target_email)
          raise NotEligibleError, "No recipient email is available for this waiver link"
        end

        now = Time.current
        link = target_ticket.waiver_signing_links
          .where(
            holder_generation: target_ticket.waiver_generation,
            pass_admission_number: admission_number,
            used_at: nil,
            revoked_at: nil
          )
          .order(:id).last

        if link&.expired?(at: now)
          link.revoke!(at: now)
          link = nil
        end

        if link.nil?
          link = target_ticket.waiver_signing_links.create!(
            order: target_ticket.order,
            event: target_ticket.event,
            holder_generation: target_ticket.waiver_generation,
            pass_admission_number: admission_number,
            recipient_email: target_email,
            participant_name: participant_name.presence || target_ticket.attendee_name,
            locale: locale.presence || target_ticket.order.locale || AppLocale::DEFAULT,
            sent_at: send_email ? now : nil,
            expires_at: default_expires_at_for_ticket(target_ticket, now: now)
          )
        elsif send_email && link.sent_at.nil?
          link.update!(sent_at: now)
        end

        delivery = if send_email
          EmailService.send_waiver_sign_link_async(link, requested_by: requested_by, resend: resend)
        end
        { link: link, delivery: delivery }
      end

      def resend!(ticket:, actor:, recipient_email: nil, pass_admission_number: nil, request: nil)
        target_ticket = Waivers::TicketStatus.signing_ticket_for(ticket)
        admission_number = Waivers::TicketStatus.admission_number_for(ticket, pass_admission_number: pass_admission_number)
        result = nil
        target_ticket.with_entry_lock(actor: actor) do
          target_ticket.reload
          unless target_ticket.issued? || target_ticket.checked_in?
            raise NotEligibleError, "Only active tickets can receive a waiver link"
          end
          if target_ticket.order.cancelled? || target_ticket.order.refunded? || target_ticket.order.expired?
            raise NotEligibleError, "This order is no longer active"
          end

          status = Waivers::TicketStatus.for(target_ticket, pass_admission_number: admission_number)
          unless status.waiver_required? && !status.waiver_signed?
            raise NotEligibleError, "This ticket has no pending waivers"
          end

          now = Time.current
          existing = target_ticket.waiver_signing_links
            .where(
              holder_generation: target_ticket.waiver_generation,
              pass_admission_number: admission_number,
              used_at: nil,
              revoked_at: nil
            )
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
              ticket: target_ticket,
              pass_admission_number: admission_number,
              recipient_email: recipient_email,
              participant_name: ticket.attendee_name.presence || target_ticket.attendee_name,
              locale: target_ticket.order.locale,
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
            organization: target_ticket.event.organization,
            event: target_ticket.event,
            metadata: { ticket_id: target_ticket.id, message_delivery_id: delivery&.id }.compact,
            request: request
          )
          result = { link: link, delivery: delivery }
        end
        result
      end

      private

      def default_expires_at_for_ticket(ticket, now:)
        events = Event.where(id: Waivers::TicketStatus.event_ids_for_signing_ticket(ticket)).to_a
        expiries = events.map { |ev| WaiverSigningLink.default_expires_at_for(ev, now: now) }
        expiries.max || WaiverSigningLink.default_expires_at_for(ticket.event, now: now)
      end
    end
  end
end

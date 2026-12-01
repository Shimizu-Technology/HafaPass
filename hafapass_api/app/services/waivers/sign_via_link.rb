# frozen_string_literal: true

module Waivers
  class SignViaLink
    class Error < StandardError; end
    class NotFoundError < Error; end
    class SigningError < Error; end

    class << self
      def lookup(token:)
        link = WaiverSigningLink.find_by_raw_token(token)
        raise NotFoundError, "This waiver link is invalid or no longer available" unless link

        raw_ticket = Ticket.includes(:event, :order, :ticket_type, :waiver_acceptances,
          parent_ticket: [:event, :order, :ticket_type, :waiver_acceptances]).find(link.ticket_id)
        ticket = Waivers::TicketStatus.signing_ticket_for(raw_ticket)
        event = ticket.event
        waivers = Waivers::TicketStatus.applicable_waivers_for(ticket)
        acceptances_by_waiver = current_acceptances_by_waiver(ticket)

        state = link_state(link, ticket, waivers, acceptances_by_waiver)

        # Inactive links (already signed/used, expired, revoked, cancelled)
        # return only their status and public event context — never participant,
        # guardian, relationship, or signature details.
        if state != "pending"
          return {
            status: state,
            all_signed: state == "signed",
            event: event_payload(event)
          }
        end

        {
          status: state,
          all_signed: false,
          expires_at: link.expires_at,
          participant_name: link.participant_name.presence || ticket.attendee_name.presence || ticket.order.buyer_name,
          ticket: {
            id: ticket.id,
            code: "HP-T#{ticket.id}",
            ticket_type_name: ticket.ticket_type.name,
            attendee_name: ticket.attendee_name
          },
          event: event_payload(event),
          waivers: waivers.map { |waiver| serialize_waiver(waiver, acceptances_by_waiver[waiver.id]) }
        }
      end

      def sign!(token:, waivers_payload:, ip_address: nil, user_agent: nil)
        link = WaiverSigningLink.find_by_raw_token(token)
        raise NotFoundError, "This waiver link is invalid or no longer available" unless link

        entries = normalize_entries(waivers_payload)
        raise SigningError, "Provide waiver signature details to continue" if entries.empty?

        affected_event_ids = []
        result = nil
        target_ticket = Waivers::TicketStatus.signing_ticket_for(link.ticket)
        target_ticket.with_entry_lock do
          link.lock!
          ticket = target_ticket.reload
          event = ticket.event
          affected_event_ids = Waivers::TicketStatus.event_ids_for_signing_ticket(ticket)

          ensure_signable!(link, ticket)

          waivers = Waivers::TicketStatus.applicable_waivers_for(ticket)
          waivers_by_id = waivers.index_by(&:id)
          acceptances_by_waiver = current_acceptances_by_waiver(ticket)
          now = Time.current

          entries_by_waiver = {}
          entries.each do |entry|
            waiver_id = Integer((entry[:event_waiver_id] || entry["event_waiver_id"]).to_s, exception: false)
            raise SigningError, "Waiver not found for this ticket" unless waiver_id && waivers_by_id.key?(waiver_id)
            raise SigningError, "Duplicate waiver submission" if entries_by_waiver.key?(waiver_id)

            entries_by_waiver[waiver_id] = entry
          end

          waivers.each do |waiver|
            next if acceptances_by_waiver[waiver.id]

            entry = entries_by_waiver[waiver.id]
            if waiver.required? && entry.nil?
              raise SigningError, "You must sign #{waiver.title} before continuing"
            end
            next unless entry

            validated = Waivers::SignatureValidator.validate!(
              waiver: waiver,
              entry: entry,
              event: waiver.event,
              fallback_participant_name: link.participant_name.presence || ticket.attendee_name,
              at: now
            )

            acceptance = ticket.order.waiver_acceptances.create!(
              ticket: ticket,
              event_waiver: waiver,
              waiver_signing_link: link,
              signing_link_recipient_email: link.recipient_email,
              holder_generation: ticket.waiver_generation,
              version: validated.fetch("version"),
              content_digest: validated.fetch("content_digest"),
              participant_name: validated.fetch("participant_name"),
              signed_name: validated.fetch("signed_name"),
              is_minor: validated.fetch("is_minor"),
              minor_age: validated["minor_age"],
              minor_date_of_birth: validated["minor_date_of_birth"],
              guardian_name: validated["guardian_name"],
              guardian_signed_name: validated["guardian_signed_name"],
              guardian_relationship: validated["guardian_relationship"],
              ip_address: ip_address,
              user_agent: user_agent,
              signing_method: "sign_later_link",
              accepted_at: now
            )
            acceptances_by_waiver[waiver.id] = acceptance
          end

          required_waivers = waivers.select(&:required?)
          all_required_signed = required_waivers.all? { |waiver| acceptances_by_waiver.key?(waiver.id) }
          link.update!(used_at: now) if all_required_signed && link.used_at.nil?

          result = {
            status: all_required_signed ? "signed" : "pending",
            all_signed: all_required_signed,
            ticket: {
              id: ticket.id,
              code: "HP-T#{ticket.id}",
              ticket_type_name: ticket.ticket_type.name,
              attendee_name: ticket.attendee_name
            },
            event: event_payload(event),
            waivers: waivers.map { |waiver| serialize_waiver(waiver, acceptances_by_waiver[waiver.id]) }
          }
        end

        # Invalidate manifest confirmation cache after commit for the ticket's
        # event and (for passes) every included night event so door scanners
        # pick up waiver_signed: true on their very next manifest refresh.
        affected_event_ids.each do |eid|
          Rails.cache.delete("admissions/manifest_confirmed/#{eid}")
        end
        result
      rescue Waivers::SignatureValidator::ValidationError => e
        raise SigningError, e.message
      rescue ActiveRecord::RecordInvalid => e
        raise SigningError, e.record.errors.full_messages.to_sentence
      end

      private

      def event_payload(event)
        {
          id: event.id,
          title: event.title,
          starts_at: event.starts_at,
          ends_at: event.ends_at,
          timezone: event.timezone,
          venue_name: event.venue_name,
          seller_name: SellerIdentity.for_event(event).seller_name
        }
      end

      def normalize_entries(payload)
        return [] if payload.blank?

        list = payload.is_a?(Array) ? payload : [payload]
        list.map do |item|
          raise SigningError, "Each waiver submission must be an object" unless item.respond_to?(:to_h)

          item.respond_to?(:to_unsafe_h) ? item.to_unsafe_h : item.to_h
        end
      end

      def current_acceptances_by_waiver(ticket)
        rows = ticket.waiver_acceptances.where(holder_generation: ticket.waiver_generation).to_a
        rows.index_by(&:event_waiver_id)
      end

      def link_state(link, ticket, waivers, acceptances_by_waiver)
        return "cancelled" if ticket.cancelled? || ticket.order.cancelled? || ticket.order.refunded? || ticket.order.expired?
        return "revoked" if link.revoked_at.present? || ticket.transferred? || link.holder_generation != ticket.waiver_generation

        required_waivers = waivers.select(&:required?)
        if link.used_at.present? || (required_waivers.any? && required_waivers.all? { |w| acceptances_by_waiver[w.id]&.version == w.version })
          return "signed"
        end
        return "expired" if link.expired?

        "pending"
      end

      def ensure_signable!(link, ticket)
        if ticket.cancelled? || ticket.order.cancelled? || ticket.order.refunded? || ticket.order.expired?
          raise SigningError, "This ticket has been cancelled and no longer needs a waiver"
        end
        if ticket.transferred? || link.revoked_at.present? || link.holder_generation != ticket.waiver_generation
          raise SigningError, "This waiver link is no longer valid"
        end
        if link.used_at.present?
          raise SigningError, "This waiver has already been signed"
        end
        if link.expired?
          raise SigningError, "This waiver link has expired. Contact the event organizer for a new link."
        end
      end

      def serialize_waiver(waiver, acceptance)
        {
          id: waiver.id,
          title: waiver.title,
          body: waiver.body,
          version: waiver.version,
          content_digest: waiver.content_digest,
          required: waiver.required,
          collect_minor_age_mode: waiver.collect_minor_age_mode,
          signed: acceptance.present? && acceptance.version == waiver.version,
          acceptance: acceptance ? {
            id: acceptance.id,
            participant_name: acceptance.participant_name,
            signed_name: acceptance.signed_name,
            is_minor: acceptance.is_minor,
            guardian_name: acceptance.guardian_name,
            guardian_relationship: acceptance.guardian_relationship,
            accepted_at: acceptance.accepted_at
          } : nil
        }
      end
    end
  end
end

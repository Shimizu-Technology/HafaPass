# frozen_string_literal: true

module Waivers
  class SignViaLink
    class Error < StandardError
      attr_reader :code

      def initialize(message = nil, code: nil)
        @code = code
        super(message)
      end
    end

    class NotFoundError < Error
      def initialize(message = nil, code: "waiver_link_not_found")
        super(message, code: code || "waiver_link_not_found")
      end
    end

    class SigningError < Error
      def initialize(message = nil, code: "waiver_validation_failed")
        super(message, code: code || "waiver_validation_failed")
      end
    end

    class << self
      def lookup(token:)
        link = WaiverSigningLink.find_by_raw_token(token)
        raise NotFoundError, "This waiver link is invalid or no longer available" unless link

        raw_ticket = Ticket.includes(:event, :order, :ticket_type, :waiver_acceptances,
          parent_ticket: [:event, :order, :ticket_type, :waiver_acceptances]).find(link.ticket_id)
        ticket = Waivers::TicketStatus.signing_ticket_for(raw_ticket)
        admission_number = link.pass_admission_number
        event = ticket.event
        waivers = Waivers::TicketStatus.applicable_waivers_for(ticket)
        acceptances_by_waiver = current_acceptances_by_waiver(ticket, pass_admission_number: admission_number)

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

        participant_name = link.participant_name.presence ||
          admission_attendee_name(ticket, admission_number) ||
          ticket.attendee_name.presence ||
          ticket.order.buyer_name

        {
          status: state,
          all_signed: false,
          expires_at: link.expires_at,
          participant_name: participant_name,
          ticket: ticket_payload(ticket, admission_number: admission_number, attendee_name: participant_name),
          event: event_payload(event),
          waivers: waivers.map { |waiver| serialize_waiver(waiver, acceptances_by_waiver[waiver.id]) }
        }
      end

      def sign!(token:, waivers_payload:, expected_required_waiver_ids: nil, ip_address: nil, user_agent: nil)
        link = WaiverSigningLink.find_by_raw_token(token)
        raise NotFoundError, "This waiver link is invalid or no longer available" unless link

        entries = normalize_entries(waivers_payload)
        raise SigningError, "Provide waiver signature details to continue" if entries.empty?
        expected_required_ids = Waivers::SignatureValidator.normalize_expected_required_waiver_ids(expected_required_waiver_ids)

        result = nil
        target_ticket = Waivers::TicketStatus.signing_ticket_for(link.ticket)
        with_signing_lock(target_ticket) do |ticket, children|
          link.lock!
          event = ticket.event
          admission_number = link.pass_admission_number

          ensure_signable!(link, ticket)

          waivers = Waivers::TicketStatus.applicable_waivers_for(ticket)
          waivers_by_id = waivers.index_by(&:id)
          acceptances_by_waiver = current_acceptances_by_waiver(ticket, pass_admission_number: admission_number)
          now = Time.current

          entries_by_waiver = {}
          entries.each do |entry|
            waiver_id = Integer((entry[:event_waiver_id] || entry["event_waiver_id"]).to_s, exception: false)
            unless waiver_id && waivers_by_id.key?(waiver_id)
              code = obsolete_event_waiver_id?(ticket, waiver_id) ? "waiver_version_mismatch" : "waiver_validation_failed"
              raise SigningError.new("Waiver not found for this ticket", code: code)
            end
            raise SigningError, "Duplicate waiver submission" if entries_by_waiver.key?(waiver_id)

            entries_by_waiver[waiver_id] = entry
          end

          waivers.each do |waiver|
            next if acceptances_by_waiver[waiver.id]

            entry = entries_by_waiver[waiver.id]
            if waiver.required? && entry.nil?
              code = missing_required_waiver_stale?(waivers, acceptances_by_waiver, entries_by_waiver, expected_required_ids) ? "waiver_version_mismatch" : "waiver_validation_failed"
              raise SigningError.new("You must sign #{waiver.title} before continuing", code: code)
            end
            next unless entry

            validated = Waivers::SignatureValidator.validate!(
              waiver: waiver,
              entry: entry,
              event: waiver.event,
              fallback_participant_name: link.participant_name.presence || admission_attendee_name(ticket, admission_number, children: children) || ticket.attendee_name,
              at: now
            )

            acceptance = ticket.order.waiver_acceptances.create!(
              ticket: ticket,
              event_waiver: waiver,
              waiver_signing_link: link,
              signing_link_recipient_email: link.recipient_email,
              holder_generation: ticket.waiver_generation,
              pass_admission_number: admission_number,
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

          # Bump admission_manifest_generation on the already-locked event(s)
          # so every scanner's background manifest poll rebuilds and reflects
          # waiver_signed: true across all Puma processes.
          locked_event_ids = [ticket.event_id, *Array(children).map(&:event_id)].compact.uniq
          Event.where(id: locked_event_ids).update_all("admission_manifest_generation = admission_manifest_generation + 1")

          result = {
            status: all_required_signed ? "signed" : "pending",
            all_signed: all_required_signed,
            ticket: ticket_payload(ticket, admission_number: admission_number, attendee_name: link.participant_name.presence || ticket.attendee_name),
            event: event_payload(event),
            waivers: waivers.map { |waiver| serialize_waiver(waiver, acceptances_by_waiver[waiver.id]) }
          }
        end

        result
      rescue Passes::Locking::LockSetChanged
        raise SigningError.new("This pass was updated while signing. Please try again.", code: "waiver_pass_updated")
      rescue Waivers::SignatureValidator::ValidationError => e
        raise SigningError.new(e.message, code: e.code)
      rescue ActiveRecord::RecordInvalid => e
        already_signed = e.record.is_a?(WaiverAcceptance) &&
          e.record.errors.details[:event_waiver_id].any? { |detail| detail[:error] == :taken }
        raise SigningError.new(
          e.record.errors.full_messages.to_sentence,
          code: already_signed ? "waiver_already_signed" : "waiver_validation_failed"
        )
      rescue ActiveRecord::RecordNotUnique
        raise SigningError.new("This waiver has already been signed", code: "waiver_already_signed")
      end

      private

      # Match TicketTransfers::Manager's lock prefix so transfer acceptance and
      # waiver signing serialize cleanly without lock-mode upgrades or cycles.
      def with_signing_lock(target_ticket)
        if target_ticket.pass_parent?
          Passes::Transfer.with_locked_pass(target_ticket) do |parent, children|
            yield parent, children
          end
        else
          target_ticket.with_entry_lock do
            yield target_ticket.reload, nil
          end
        end
      end

      def admission_attendee_name(ticket, admission_number, children: nil)
        return nil unless ticket.pass_parent? && ticket.ticket_type.admissions_for_pass > 1

        if children
          children.find { |child| child.pass_admission_number == admission_number }&.attendee_name.presence
        else
          ticket.child_tickets.where(pass_admission_number: admission_number).pick(:attendee_name).presence
        end
      end

      def ticket_payload(ticket, admission_number:, attendee_name:)
        payload = {
          id: ticket.id,
          code: "HP-T#{ticket.id}",
          ticket_type_name: ticket.ticket_type.name,
          attendee_name: attendee_name
        }
        admissions = ticket.ticket_type.admissions_for_pass
        if admissions > 1
          payload[:pass_admission_number] = admission_number
          payload[:admissions_per_night] = admissions
        end
        payload
      end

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

      def current_acceptances_by_waiver(ticket, pass_admission_number:)
        rows = ticket.waiver_acceptances.where(
          holder_generation: ticket.waiver_generation,
          pass_admission_number: pass_admission_number
        ).to_a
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
          raise SigningError.new("This ticket has been cancelled and no longer needs a waiver", code: "waiver_cancelled")
        end
        if ticket.transferred? || link.revoked_at.present? || link.holder_generation != ticket.waiver_generation
          raise SigningError.new("This waiver link is no longer valid", code: "waiver_revoked")
        end
        if link.used_at.present?
          raise SigningError.new("This waiver has already been signed", code: "waiver_already_signed")
        end
        if link.expired?
          raise SigningError.new(
            "This waiver link has expired. Contact the event organizer for a new link.",
            code: "waiver_expired"
          )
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

      def obsolete_event_waiver_id?(ticket, waiver_id)
        return false unless waiver_id&.positive?

        event_ids = Waivers::TicketStatus.event_ids_for_signing_ticket(ticket)
        EventWaiver.where(id: waiver_id, event_id: event_ids).exists?
      end

      # Advisory classification only: distinguishes a required-waiver set that
      # changed after form load (refresh) from an incomplete current form. Never
      # relaxes required-waiver enforcement or expands authorization.
      def missing_required_waiver_stale?(waivers, acceptances_by_waiver, entries_by_waiver, expected_required_ids)
        return false if expected_required_ids.nil?

        missing_required_ids = waivers.filter_map do |waiver|
          waiver.id if waiver.required? && !acceptances_by_waiver.key?(waiver.id) && !entries_by_waiver.key?(waiver.id)
        end
        (missing_required_ids - expected_required_ids).any?
      end
    end
  end
end

# frozen_string_literal: true

module Waivers
  class AcceptancesCsv
    HEADER = [
      "Event",
      "Order #",
      "Ticket",
      "Ticket type",
      "Waiver title",
      "Waiver version",
      "Content digest",
      "Status",
      "Participant name",
      "Signer name",
      "Minor",
      "Minor age",
      "Minor DOB",
      "Guardian name",
      "Guardian signature",
      "Guardian relationship",
      "Signing method",
      "Signing link ID",
      "Signing link recipient",
      "Accepted at",
      "IP address",
      "User agent"
    ].freeze

    def initialize(event)
      @event = event
    end

    def header
      HEADER
    end

    def relation
      WaiverAcceptance
        .joins(:order, :event_waiver)
        .where("orders.event_id = :event_id OR event_waivers.event_id = :event_id", event_id: @event.id)
        .includes(:event_waiver, :order, ticket: :ticket_type)
        .order(:id)
    end

    def count
      WaiverAcceptance
        .joins(:order, :event_waiver)
        .where("orders.event_id = :event_id OR event_waivers.event_id = :event_id", event_id: @event.id)
        .count
    end

    def each_row
      tz = @event.timezone.presence || "Pacific/Guam"
      Enumerator.new do |yielder|
        relation.find_each(batch_size: 200) do |acceptance|
          order = acceptance.order
          ticket = acceptance.ticket
          waiver = acceptance.event_waiver
          status = if acceptance.legacy_order_level?
            "Legacy order"
          elsif acceptance.guardian_signed?
            "Guardian-signed"
          else
            "Signed"
          end
          accepted_local = acceptance.accepted_at&.in_time_zone(tz)&.strftime("%Y-%m-%d %H:%M:%S %Z")
          yielder << [
            @event.title,
            order.reference,
            ticket ? "HP-T#{ticket.id}" : "Order-level (legacy)",
            ticket&.ticket_type&.name || "",
            waiver.title,
            acceptance.version,
            acceptance.content_digest,
            status,
            acceptance.participant_name.presence || ticket&.attendee_name.presence || order.buyer_name,
            acceptance.signed_name.presence || order.buyer_name,
            acceptance.is_minor? ? "Yes" : "No",
            acceptance.minor_age,
            acceptance.minor_date_of_birth&.iso8601,
            acceptance.guardian_name,
            acceptance.guardian_signed_name,
            acceptance.guardian_relationship,
            acceptance.signing_method,
            acceptance.waiver_signing_link_id,
            acceptance.signing_link_recipient_email,
            accepted_local,
            acceptance.ip_address,
            acceptance.user_agent
          ]
        end
      end
    end
  end
end

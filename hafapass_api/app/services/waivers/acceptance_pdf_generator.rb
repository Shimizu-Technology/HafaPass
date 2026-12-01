# frozen_string_literal: true

require "prawn"

module Waivers
  class AcceptancePdfGenerator
    def initialize(acceptance)
      @acceptance = acceptance
      @waiver = acceptance.event_waiver
      @order = acceptance.order
      @ticket = acceptance.ticket
      @event = @order.event
    end

    def generate
      tz = @event.timezone.presence || "Pacific/Guam"
      accepted_local = @acceptance.accepted_at.in_time_zone(tz)
      event_start_local = @event.starts_at&.in_time_zone(tz)
      seller = SellerIdentity.for_event(@event)

      header_lines = [
        "Event: #{@event.title}",
        event_start_local ? "Event date: #{event_start_local.strftime('%A, %B %-d, %Y %-I:%M %p %Z')}" : nil,
        @event.venue_name.present? ? "Venue: #{@event.venue_name}" : nil,
        "Organizer: #{seller.seller_name}",
        "Order #: #{@order.reference}",
        @ticket ? "Ticket: HP-T#{@ticket.id} (#{@ticket.ticket_type.name})" : "Scope: Order-level (legacy)"
      ].compact

      signature_lines = build_signature_lines(accepted_local)
      all_texts = [
        "HåfaPass Signed Waiver Record",
        @waiver.title,
        "Version #{@acceptance.version}",
        @waiver.body,
        *header_lines,
        *signature_lines
      ]

      Prawn::Document.new(page_size: "LETTER", margin: 48) do |pdf|
        unsupported = PdfFonts.configure(pdf, texts: all_texts, strict: false)
        clean = ->(text) { PdfFonts.replace_unsupported(text.to_s, unsupported) }

        pdf.text clean.call("HåfaPass Signed Waiver Record"), size: 18, style: :bold, color: "0D9488"
        pdf.move_down 6
        pdf.text clean.call("#{@waiver.title} — Version #{@acceptance.version}"), size: 13, style: :bold
        pdf.text clean.call("Content SHA-256: #{@acceptance.content_digest}"), size: 8, color: "6B7280"
        pdf.move_down 10

        header_lines.each do |line|
          pdf.text clean.call(line), size: 9.5, color: "1F2937"
          pdf.move_down 3
        end

        pdf.move_down 8
        pdf.stroke_horizontal_rule
        pdf.move_down 10
        pdf.text clean.call("Waiver Text"), size: 11, style: :bold
        pdf.move_down 4
        pdf.text clean.call(@waiver.body), size: 9.5, leading: 3, color: "111827"

        pdf.move_down 14
        pdf.stroke_horizontal_rule
        pdf.move_down 10
        pdf.text clean.call("Electronic Signature & Record Details"), size: 11, style: :bold
        pdf.move_down 6
        signature_lines.each do |line|
          pdf.text clean.call(line), size: 9.5, color: "1F2937"
          pdf.move_down 4
        end

        pdf.number_pages "Record ##{@acceptance.id} · Page <page> of <total>",
          at: [pdf.bounds.left, 0], align: :center, size: 7.5, color: "6B7280"
      end.render
    end

    private

    def build_signature_lines(accepted_local)
      participant = @acceptance.participant_name.presence || @ticket&.attendee_name.presence || @order.buyer_name
      signer = @acceptance.signed_name.presence || @order.buyer_name
      lines = [
        "Participant: #{participant}",
        "Typed signature: #{signer}",
        "Minor (under 18): #{@acceptance.is_minor? ? 'Yes' : 'No'}"
      ]
      if @acceptance.is_minor?
        lines << "Minor age: #{@acceptance.minor_age}" if @acceptance.minor_age.present?
        lines << "Minor date of birth: #{@acceptance.minor_date_of_birth.iso8601}" if @acceptance.minor_date_of_birth.present?
        lines << "Parent / guardian name: #{@acceptance.guardian_name}" if @acceptance.guardian_name.present?
        lines << "Relationship: #{@acceptance.guardian_relationship}" if @acceptance.guardian_relationship.present?
        lines << "Parent / guardian typed signature: #{@acceptance.guardian_signed_name}" if @acceptance.guardian_signed_name.present?
      end
      lines << "Signed at: #{accepted_local.strftime('%Y-%m-%d %-I:%M:%S %p %Z')} (#{@acceptance.accepted_at.utc.iso8601})"
      lines << "Signing method: #{method_label(@acceptance.signing_method)}"
      lines << "Signing link ID: #{@acceptance.waiver_signing_link_id}" if @acceptance.waiver_signing_link_id.present?
      lines << "Signing link recipient: #{@acceptance.signing_link_recipient_email}" if @acceptance.signing_link_recipient_email.present?
      lines << "IP address: #{@acceptance.ip_address}" if @acceptance.ip_address.present?
      lines << "User agent: #{@acceptance.user_agent}" if @acceptance.user_agent.present?
      lines
    end

    def method_label(method)
      case method
      when "checkout" then "Checkout"
      when "sign_later_link" then "Sign-later link"
      when "legacy_order" then "Order checkout (legacy)"
      else method.to_s
      end
    end
  end
end

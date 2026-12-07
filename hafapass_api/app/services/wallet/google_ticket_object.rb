# frozen_string_literal: true

require "digest"
require "json"

module Wallet
  # The Google Wallet EventTicketClass/EventTicketObject for one recorded pass.
  # The save link and the REST update share it, so a saved object and its later
  # updates cannot drift.
  #
  # Localization model:
  # - EventTicketClass is shared across every buyer of an event. Its defaultValue
  #   stays English (en-US): venue name and address stay in the organizer's text
  #   so they match maps and signs, while eventName includes enabled non-English
  #   event titles via translatedValues when available.
  # - EventTicketObject is per-buyer. Buyer-facing translated document labels
  #   (textModulesData localizedHeader/localizedBody) use the buyer's persisted
  #   enabled order locale with valid BCP 47 language tags, falling back to
  #   en-US whenever a locale is disabled, unknown, or lacks a translated
  #   document label. Organizer-entered ticket type names and English seat
  #   labels stay tagged as en-US. Non-English passes with a translated notice
  #   include a language_notice text module explaining that shared event, venue,
  #   and ticket fields may appear in English as entered by the organizer.
  class GoogleTicketObject
    # BCP 47 language tags for Google Wallet LocalizedString payloads. English
    # stays en-US to match existing passes; language-only tags (ja, ko, fil)
    # match regional device locales such as ja-JP and ja-US.
    LANGUAGE_TAGS = {
      "en" => "en-US",
      "ja" => "ja",
      "ko" => "ko",
      "pt" => "pt-BR",
      "zh-Hant" => "zh-Hant",
      "zh" => "zh-Hans",
      "tl" => "fil"
    }.freeze

    def initialize(wallet_pass, at: Time.current)
      @wallet_pass = wallet_pass
      @ticket = wallet_pass.ticket
      @state = wallet_pass.state
      @at = at
    end

    def self.language_tag(locale)
      code = AppLocale.normalize(locale) || AppLocale::DEFAULT
      LANGUAGE_TAGS.fetch(code, LANGUAGE_TAGS.fetch(AppLocale::DEFAULT))
    end

    def self.event_class(event)
      payload = {
        id: GoogleSaveLink.class_id_for(event),
        issuerName: "HåfaPass",
        reviewStatus: ENV.fetch("GOOGLE_WALLET_CLASS_REVIEW_STATUS", "UNDER_REVIEW"),
        eventName: localized_event_name(event),
        venue: { name: localized(event.venue_name.to_s), address: localized(event.venue_address.to_s) },
        dateTime: { start: event.starts_at&.iso8601, end: (event.ends_at || event.starts_at)&.iso8601 }
      }
      if (public_loc = VenueDirections.public_location(event))&.coordinates?
        payload[:locations] = [{
          latitude: public_loc.latitude,
          longitude: public_loc.longitude
        }]
      end
      payload
    end

    def self.localized_event_name(event)
      translations = (AppLocale.enabled - [AppLocale::DEFAULT]).filter_map do |code|
        title = event.content_for(code)[:title]
        next if title.blank? || title == event.title

        { language: language_tag(code), value: title }
      end
      localized(event.title, translated_values: translations)
    end

    def self.localized(value, language: LANGUAGE_TAGS.fetch(AppLocale::DEFAULT), translated_values: [])
      payload = { defaultValue: { language: language, value: value } }
      payload[:translatedValues] = translated_values if translated_values.any?
      payload
    end

    def event_class
      self.class.event_class(ticket.event)
    end

    # Only a current, admissible credential carries a barcode. Updates replace
    # the whole object, so omitting it removes a dead QR from the saved pass.
    def ticket_object
      {
        id: wallet_pass.serial_number,
        classId: class_id,
        state: state.google_state(at: at),
        # A replaced object (e.g. the sender's after a transfer) never shows the
        # current holder's name, seat or ticket type.
        ticketHolderName: state.current_credential? ? ticket.attendee_name.to_s : nil,
        ticketNumber: ticket.id.to_s,
        ticketType: ticket_type_value,
        textModulesData: text_modules_data,
        barcode: state.barcode? ? { type: "QR_CODE", value: ticket.scan_credential, alternateText: "HåfaPass #{ticket.id}" } : nil
      }.compact
    end

    # Covers the event class too, so a rename or reschedule counts as a change.
    def content_digest
      Digest::SHA256.hexdigest(JSON.generate([ticket_object, event_class]))
    end

    private

    attr_reader :wallet_pass, :ticket, :state, :at

    def class_id
      GoogleSaveLink.class_id_for(ticket.event)
    end

    def ticket_type_value
      return unless state.current_credential?

      value = [ticket.ticket_type.name, ticket.seat_label].compact.join(" · ")
      localized(value)
    end

    def text_modules_data
      modules = [
        text_module(
          id: "status",
          header: state.label(:status_header),
          header_locale: state.label_locale(:status_header),
          body: state.status_label,
          body_locale: state.status_label_locale
        )
      ]
      if state.english_details_notice?
        modules << text_module(
          id: "language_notice",
          header: state.label(:english_details_notice_header),
          header_locale: state.label_locale(:english_details_notice_header),
          body: state.label(:english_details_notice_body),
          body_locale: state.label_locale(:english_details_notice_body)
        )
      end
      modules
    end

    def text_module(id:, header:, header_locale:, body:, body_locale:)
      {
        id: id,
        header: header,
        body: body,
        localizedHeader: localized(header, language: self.class.language_tag(header_locale)),
        localizedBody: localized(body, language: self.class.language_tag(body_locale))
      }
    end

    def localized(value, language: LANGUAGE_TAGS.fetch(AppLocale::DEFAULT), translated_values: [])
      self.class.localized(value, language: language, translated_values: translated_values)
    end
  end
end

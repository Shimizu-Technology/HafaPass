# frozen_string_literal: true

require "openssl"

module RosterImports
  # Purpose-scoped, event-scoped keyed HMAC-SHA256 digests for external roster IDs.
  # Preserves leading zeros and Unicode text while never persisting raw IDs.
  class AliasDigest
    PURPOSE = "hafapass:roster_alias:v1"

    class << self
      def member_id(event_id:, raw_value:)
        normalized = normalize_identifier(raw_value)
        return nil if normalized.nil?

        compute(event_id: event_id, kind: "member_id", scope: nil, value: normalized)
      end

      def registration_number(event_id:, source_scope:, raw_value:)
        normalized = normalize_identifier(raw_value)
        return nil if normalized.nil?

        scope = source_scope.to_s
        raise ArgumentError, "Invalid source_scope" unless RosterImportPreview::SOURCE_SCOPES.include?(scope)

        compute(event_id: event_id, kind: "registration_number", scope: scope, value: normalized)
      end

      def contact_hold_email(event_id:, raw_value:)
        normalized = normalize_contact_email(raw_value)
        return nil if normalized.nil?

        compute(event_id: event_id, kind: "contact_hold_email", scope: nil, value: normalized)
      end

      def manual_idempotency_key(event_id:, idempotency_key:)
        compute(event_id: event_id, kind: "manual_key", scope: nil, value: idempotency_key.to_s)
      end

      def manual_request_payload(event_id:, payload:)
        compute(event_id: event_id, kind: "manual_request", scope: nil, value: JSON.generate(payload))
      end

      def normalize_identifier(raw_value)
        return nil if raw_value.nil?

        text = raw_value.to_s.strip
        return nil if text.empty?

        text.unicode_normalize(:nfc)
      end

      def normalize_contact_email(raw_value)
        return nil if raw_value.nil?

        text = raw_value.to_s.strip.downcase
        return nil if text.empty?

        text
      end

      private

      def compute(event_id:, kind:, scope:, value:)
        secret = Config.alias_secret!
        parts = [PURPOSE, kind, "event:#{Integer(event_id)}"]
        parts << "source:#{scope}" if scope
        parts << value
        OpenSSL::HMAC.hexdigest("SHA256", secret, parts.join(":"))
      end
    end
  end
end

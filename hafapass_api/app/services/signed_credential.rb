# frozen_string_literal: true

require "concurrent/map"
require "base64"

class SignedCredential
  VERIFIERS = Concurrent::Map.new

  class << self
    def issue(namespace:, payload:, expires_at: nil)
      verifier(namespace).generate(payload, expires_at: expires_at, purpose: namespace)
    end

    def verify(namespace:, token:)
      verifier(namespace).verified(token.to_s, purpose: namespace)
    rescue ActiveSupport::MessageVerifier::InvalidSignature, JSON::ParserError
      nil
    end

    def verify_with_expiry(namespace:, token:)
      signed = token.to_s
      payload = verify(namespace: namespace, token: signed)
      return if payload.nil?

      # MessageVerifier checks the signature, purpose and expiry, but returns
      # only the payload. Read the authenticated JSON expiry from the known
      # Rails metadata envelopes (both the original `message` and current `data`).
      encoded, = signed.rpartition("--")
      envelope = JSON.parse(Base64.urlsafe_decode64(encoded.tr("+/", "-_")))
      metadata = envelope["_rails"] if envelope.is_a?(Hash)
      return unless metadata.is_a?(Hash) && metadata["pur"] == namespace &&
        (metadata.key?("data") || metadata.key?("message")) && metadata["exp"].is_a?(String)

      [payload, Time.iso8601(metadata["exp"])]
    rescue ArgumentError, JSON::ParserError
      nil
    end

    private

    def verifier(namespace)
      VERIFIERS.compute_if_absent(namespace) do
        secret = Rails.application.key_generator.generate_key("hafapass/#{namespace}", 32)
        ActiveSupport::MessageVerifier.new(secret, digest: "SHA256", serializer: JSON, url_safe: true)
      end
    end
  end
end

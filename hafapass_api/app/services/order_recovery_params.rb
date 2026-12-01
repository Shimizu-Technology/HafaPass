# frozen_string_literal: true

# Shared body-only parameter extractor for POST /api/v1/order_lookup so
# Rack::Attack and Api::V1::OrderRecoveryController always read the exact same
# buyer_email and reference with identical precedence and size bounds, never
# reading from the query string.
class OrderRecoveryParams
  MAX_BODY_BYTES = OrderRecoveryBodyLimit::MAX_BODY_BYTES
  PATH_PATTERN = OrderRecoveryBodyLimit::PATH_PATTERN

  Result = Data.define(:buyer_email, :reference, :too_large) do
    def too_large?
      too_large
    end
  end

  def self.extract(request)
    if OrderRecoveryBodyLimit.content_length_too_large?(request.env, max_bytes: MAX_BODY_BYTES)
      return Result.new(buyer_email: nil, reference: nil, too_large: true)
    end

    body_io = request.body
    if body_io
      body_io.rewind if body_io.respond_to?(:rewind)
      raw = body_io.read(MAX_BODY_BYTES + 1).to_s
      body_io.rewind if body_io.respond_to?(:rewind)
      return Result.new(buyer_email: nil, reference: nil, too_large: true) if raw.bytesize > MAX_BODY_BYTES
    else
      raw = ""
    end

    parsed = parse_body(request, raw)
    email = normalize_string(parsed["buyer_email"])&.downcase
    reference = normalize_string(parsed["reference"])&.upcase
    Result.new(buyer_email: email, reference: reference, too_large: false)
  end

  def self.email(request)
    extract(request).buyer_email
  end

  def self.parse_body(request, raw)
    return {} if raw.empty?

    if request.media_type == "application/json"
      value = JSON.parse(raw)
      value.is_a?(Hash) ? value : {}
    elsif request.form_data?
      value = request.POST
      request.body.rewind if request.body.respond_to?(:rewind)
      value.is_a?(Hash) ? value : {}
    else
      {}
    end
  rescue JSON::ParserError, IOError, ActionController::BadRequest, Rack::QueryParser::ParserError,
         Rack::Multipart::Error
    {}
  end
  private_class_method :parse_body

  def self.normalize_string(value)
    return nil unless value.is_a?(String)

    value.strip.presence
  end
  private_class_method :normalize_string
end

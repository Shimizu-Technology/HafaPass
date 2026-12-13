# frozen_string_literal: true

require "json"
require "rack"
require "stringio"

# Enforces aligned request-body size bounds, valid JSON/form body parsing, and
# body-only token extraction on public sponsor claim endpoints before
# Rack::Attack throttles and before Rails dispatches to SponsorClaimsController.
class SponsorClaimBodyLimit
  # Lookup only carries `token` and an optional `idempotency_key` (<= 255 B).
  MAX_LOOKUP_BODY_BYTES = 16_384
  # Submit carries up to 25 recipients x 20 lines plus up to
  # Sponsors::ClaimService::MAX_CLAIM_AGE_SCOPE_ENTRIES (50,000) age-scope
  # entries (~7 MiB JSON), safely below Puma's 12 MiB http_content_length_limit.
  MAX_SUBMIT_BODY_BYTES = 8 * 1024 * 1024

  LOOKUP_PATH_PATTERN = %r{\A/+api/+v1/+sponsor_claims/+lookup(?:\.[^/]+)?/*\z}
  SUBMIT_PATH_PATTERN = %r{\A/+api/+v1/+sponsor_claims(?:\.[^/]+)?/*\z}
  JSON_MEDIA_TYPES = %w[application/json text/x-json application/jsonrequest application/problem+json].freeze
  BODY_TOKEN_ENV_KEY = "hafapass.sponsor_claim_body_token"

  def self.lookup_match?(request_or_env)
    post_request?(request_or_env) && normalized_path(request_or_env).match?(LOOKUP_PATH_PATTERN)
  end

  def self.submit_match?(request_or_env)
    post_request?(request_or_env) && normalized_path(request_or_env).match?(SUBMIT_PATH_PATTERN)
  end

  def self.match?(request_or_env)
    lookup_match?(request_or_env) || submit_match?(request_or_env)
  end

  def self.max_bytes_for(request_or_env)
    if lookup_match?(request_or_env)
      MAX_LOOKUP_BODY_BYTES
    elsif submit_match?(request_or_env)
      MAX_SUBMIT_BODY_BYTES
    end
  end

  def self.json_media_type?(media_type)
    normalized = media_type.to_s.downcase
    return false if normalized.empty?

    if defined?(Mime::LOOKUP)
      mime = Mime::LOOKUP[normalized]
      return true if mime&.symbol == :json
    end

    JSON_MEDIA_TYPES.include?(normalized)
  end

  def self.content_length_too_large?(env, max_bytes:)
    return false unless env.is_a?(Hash)

    raw_length = env["CONTENT_LENGTH"]
    return false if raw_length.nil?

    length = Integer(raw_length.to_s.strip, 10, exception: false)
    !length.nil? && length > max_bytes
  end

  # Extracts the claim token strictly from the POST request body (JSON or
  # form-encoded body — never from URL query parameters), enforcing the exact
  # same size ceiling used by the middleware and controller.
  def self.extract_body_token(req)
    return req.env[BODY_TOKEN_ENV_KEY] if req.env.key?(BODY_TOKEN_ENV_KEY)

    max_bytes = max_bytes_for(req)
    return "" unless max_bytes
    return "" if content_length_too_large?(req.env, max_bytes: max_bytes)

    body_io = req.body
    if body_io
      body_io.rewind if body_io.respond_to?(:rewind)
      raw = body_io.read(max_bytes + 1).to_s
      body_io.rewind if body_io.respond_to?(:rewind)
      return "" if raw.bytesize > max_bytes
    else
      raw = ""
    end

    if json_media_type?(req.media_type)
      return "" if raw.empty?

      parsed = JSON.parse(raw)
      raw_token = parsed.is_a?(Hash) ? parsed["token"] : nil
      raw_token.is_a?(String) ? raw_token.strip : ""
    elsif req.form_data?
      post_params = req.POST
      body_io.rewind if body_io.respond_to?(:rewind)
      raw_token = post_params.is_a?(Hash) ? post_params["token"] : nil
      raw_token.is_a?(String) ? raw_token.strip : ""
    else
      ""
    end
  rescue JSON::ParserError, IOError, EOFError, RangeError, ActionController::BadRequest,
         Rack::QueryParser::ParserError, Rack::QueryParser::ParameterTypeError,
         Rack::QueryParser::InvalidParameterError, Rack::Multipart::Error
    ""
  end

  def self.post_request?(request_or_env)
    if request_or_env.is_a?(Hash)
      request_or_env["REQUEST_METHOD"].to_s.upcase == "POST"
    else
      request_or_env.post?
    end
  end
  private_class_method :post_request?

  def self.normalized_path(request_or_env)
    raw = if request_or_env.is_a?(Hash)
      "#{request_or_env['SCRIPT_NAME']}#{request_or_env['PATH_INFO']}"
    else
      request_or_env.path.to_s
    end
    Rack::Utils.unescape_path(raw).b.downcase
  end
  private_class_method :normalized_path

  def initialize(app)
    @app = app
  end

  def call(env)
    max_bytes = self.class.max_bytes_for(env)
    return @app.call(env) unless max_bytes
    return too_large_response if self.class.content_length_too_large?(env, max_bytes: max_bytes)

    chunk = read_bounded_body(env, max_bytes)
    return too_large_response if chunk.nil?

    req = Rack::Request.new(env)
    token = parse_and_extract_token(req, chunk)
    return malformed_body_response if token.nil?

    env[BODY_TOKEN_ENV_KEY] = token
    @app.call(env)
  end

  private

  def read_bounded_body(env, max_bytes)
    input = env["rack.input"]
    return "" unless input

    input.rewind if input.respond_to?(:rewind)
    chunk = input.read(max_bytes + 1).to_s
    if chunk.bytesize > max_bytes
      input.rewind if input.respond_to?(:rewind)
      return nil
    end

    if input.respond_to?(:rewind)
      input.rewind
    else
      env["rack.input"] = StringIO.new(chunk)
    end
    chunk
  end

  def parse_and_extract_token(req, chunk)
    if self.class.json_media_type?(req.media_type)
      return nil if chunk.strip.empty?

      parsed = JSON.parse(chunk)
      return nil unless parsed.is_a?(Hash)

      raw_token = parsed["token"]
      raw_token.is_a?(String) ? raw_token.strip : ""
    elsif req.form_data?
      post_params = req.POST
      input = req.env["rack.input"]
      input.rewind if input.respond_to?(:rewind)
      raw_token = post_params.is_a?(Hash) ? post_params["token"] : nil
      raw_token.is_a?(String) ? raw_token.strip : ""
    else
      ""
    end
  rescue JSON::ParserError, IOError, EOFError, RangeError, Rack::QueryParser::ParserError,
         Rack::QueryParser::ParameterTypeError, Rack::QueryParser::InvalidParameterError,
         Rack::Multipart::Error
    nil
  end

  def too_large_response
    [
      413,
      {
        "content-type" => "application/json",
        "cache-control" => "no-store",
        "referrer-policy" => "no-referrer"
      },
      [{ error: "Request body is too large." }.to_json]
    ]
  end

  def malformed_body_response
    [
      400,
      {
        "content-type" => "application/json",
        "cache-control" => "no-store",
        "referrer-policy" => "no-referrer"
      },
      [{ error: "Invalid request body." }.to_json]
    ]
  end
end

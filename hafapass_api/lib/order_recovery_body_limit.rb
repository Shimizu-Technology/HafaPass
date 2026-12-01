# frozen_string_literal: true

require "stringio"

# Enforces the 16 KB body size ceiling on POST /api/v1/order_lookup before
# Rack::Attack or Rails routes/parses request parameters (including
# request.filtered_parameters).
class OrderRecoveryBodyLimit
  MAX_BODY_BYTES = 16_384
  # Matches the exact paths Rails routes for `post "order_lookup", format: false`
  # (including repeated/trailing slashes normalized by ActionDispatch::Journey).
  PATH_PATTERN = %r{\A/+api/+v1/+order_lookup/*\z}

  def self.match?(request_or_env)
    if request_or_env.is_a?(Hash)
      method = request_or_env["REQUEST_METHOD"].to_s.upcase
      path = "#{request_or_env['SCRIPT_NAME']}#{request_or_env['PATH_INFO']}"
      method == "POST" && path.match?(PATH_PATTERN)
    else
      request_or_env.post? && request_or_env.path.to_s.match?(PATH_PATTERN)
    end
  end

  def self.content_length_too_large?(env, max_bytes: MAX_BODY_BYTES)
    return false unless env.is_a?(Hash)

    raw_length = env["CONTENT_LENGTH"]
    return false if raw_length.nil?

    length = Integer(raw_length.to_s.strip, 10, exception: false)
    !length.nil? && length > max_bytes
  end

  def initialize(app, max_bytes: MAX_BODY_BYTES)
    @app = app
    @max_bytes = max_bytes
  end

  def call(env)
    return @app.call(env) unless self.class.match?(env)
    return too_large_response if self.class.content_length_too_large?(env, max_bytes: @max_bytes)

    input = env["rack.input"]
    if input
      input.rewind if input.respond_to?(:rewind)
      chunk = input.read(@max_bytes + 1).to_s
      if chunk.bytesize > @max_bytes
        input.rewind if input.respond_to?(:rewind)
        return too_large_response
      end

      if input.respond_to?(:rewind)
        input.rewind
      else
        env["rack.input"] = StringIO.new(chunk)
      end
    end

    @app.call(env)
  end

  private

  def too_large_response
    [413, { "content-type" => "application/json" }, []]
  end
end

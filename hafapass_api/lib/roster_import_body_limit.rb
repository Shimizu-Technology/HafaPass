# frozen_string_literal: true

require "stringio"

# Enforces the bounded multipart body ceiling on POST
# /api/v1/organizer/events/:event_id/roster_import_previews before Rack/Rails
# parses multipart form data or spools temp files.
class RosterImportBodyLimit
  MAX_BODY_BYTES = 5 * 1024 * 1024 + 512 * 1024 # 5 MiB CSV + multipart/mapping overhead
  PATH_PATTERN = %r{\A/+api/+v1/+organizer/+events/+[^/]+/+roster_import_previews/*\z}

  def self.match?(env)
    return false unless env.is_a?(Hash)

    method = env["REQUEST_METHOD"].to_s.upcase
    path = "#{env['SCRIPT_NAME']}#{env['PATH_INFO']}"
    method == "POST" && path.match?(PATH_PATTERN)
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
    if input && env["CONTENT_LENGTH"].nil?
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
    body = {
      error: "Upload exceeds the 5 MiB CSV limit. Split the file or remove unused columns and try again.",
      code: "file_too_large"
    }.to_json
    [
      413,
      {
        "content-type" => "application/json",
        "cache-control" => "no-store, private",
        "pragma" => "no-cache"
      },
      [body]
    ]
  end
end

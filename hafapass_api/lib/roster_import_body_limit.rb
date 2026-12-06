# frozen_string_literal: true

require "rack"

# Protects private participant CSV roster routes before Rack/Rails parses
# multipart form data or writes temp files:
# 1. Enforces Cache-Control: no-store, private + Pragma: no-cache on EVERY
#    roster outcome (including inherited auth/admin early returns, Rack::Attack
#    throttles, and upload/multipart parse errors).
# 2. Enforces the bounded multipart body ceiling even on chunked/no-length
#    transfers via a streaming BoundedInput wrapper.
# 3. Directs Rack::Multipart::Parser tempfiles into a private 0700 per-request
#    directory under RosterImports::TempSpool.root_dir (ignoring user filenames),
#    guarantees cleanup on all handled exits, and leaves process-crash orphans
#    recoverable by OrphanTempReaper within the 1-hour ceiling.
# 4. Emits count/code-only instrumentation with zero filenames, headers, or PII.
class RosterImportBodyLimit
  class BodyTooLargeError < StandardError; end

  MAX_BODY_BYTES = 5 * 1024 * 1024 + 512 * 1024 # 5 MiB CSV + multipart/mapping overhead
  UPLOAD_PATH_PATTERN = %r{\A/+api/+v1/+organizer/+events/+[^/]+/+roster_import_previews/*\z}
  ROSTER_ROUTE_PATTERN = %r{\A/+api/+v1/+(?:organizer/+events/+[^/]+/+roster_import_previews(?:/+[^/]+(?:/+resolve_no_email)?)?|admin/+events/+[^/]+/+roster_import_erasures)/*\z}
  # Backwards-compatible alias
  PATH_PATTERN = UPLOAD_PATH_PATTERN

  # Outside ShowExceptions so Rails-generated error responses are private too.
  # The upload limiter itself must catch streaming and parser exceptions inside it.
  class NoStore
    def initialize(app)
      @app = app
    end

    def call(env)
      roster_route = RosterImportBodyLimit.roster_route?(env)
      status, headers, body = @app.call(env)
      headers = RosterImportBodyLimit.no_store_headers(headers) if roster_route
      [status, headers, body]
    end
  end

  # Streaming rack.input wrapper that bounds total bytes read even when
  # CONTENT_LENGTH is omitted (e.g. Transfer-Encoding: chunked) or smaller
  # than the actual body stream.
  class BoundedInput
    attr_reader :bytes_read

    def initialize(io, max_bytes)
      @io = io
      @max_bytes = max_bytes
      @bytes_read = 0
    end

    def read(length = nil, outbuf = nil)
      remaining = @max_bytes - @bytes_read
      if length.nil?
        chunks = +"".b
        while (part = @io.read([65_536, remaining + 1].min))
          @bytes_read += part.bytesize
          raise BodyTooLargeError if @bytes_read > @max_bytes

          chunks << part
          remaining = @max_bytes - @bytes_read
        end
        if outbuf
          outbuf.replace(chunks)
        else
          chunks
        end
      else
        to_read = [length, remaining + 1].min
        data = outbuf ? @io.read(to_read, outbuf) : @io.read(to_read)
        return nil if data.nil?

        @bytes_read += data.bytesize
        raise BodyTooLargeError if @bytes_read > @max_bytes

        data
      end
    end

    def gets
      line = @io.gets
      return nil if line.nil?

      @bytes_read += line.bytesize
      raise BodyTooLargeError if @bytes_read > @max_bytes

      line
    end

    def each
      while (line = gets)
        yield line
      end
    end

    def rewind
      @bytes_read = 0
      @io.rewind if @io.respond_to?(:rewind)
    end

    def drain!
      buf = +"".b
      while (chunk = read(65_536, buf))
        break if chunk.empty?
      end
      nil
    end
  end

  def self.drain_remaining!(env)
    input = env.is_a?(Hash) ? env["rack.input"] : nil
    input.drain! if input.is_a?(BoundedInput)
  end

  def self.match?(env)
    return false unless env.is_a?(Hash)

    method = env["REQUEST_METHOD"].to_s.upcase
    path = "#{env['SCRIPT_NAME']}#{env['PATH_INFO']}"
    method == "POST" && path.match?(UPLOAD_PATH_PATTERN)
  end

  def self.roster_route?(env)
    return false unless env.is_a?(Hash)

    path = "#{env['SCRIPT_NAME']}#{env['PATH_INFO']}"
    path.match?(ROSTER_ROUTE_PATTERN)
  end

  def self.no_store_headers(headers)
    normalized = headers ? headers.dup : {}
    normalized.delete("Cache-Control")
    normalized.delete("Pragma")
    normalized["cache-control"] = "no-store, private"
    normalized["pragma"] = "no-cache"
    normalized
  end

  def self.content_length_too_large?(env, max_bytes: MAX_BODY_BYTES)
    return false unless env.is_a?(Hash)

    raw_length = env["CONTENT_LENGTH"]
    return false if raw_length.nil?

    length = Integer(raw_length.to_s.strip, 10, exception: false)
    !length.nil? && length > max_bytes
  end

  def initialize(app, max_bytes: MAX_BODY_BYTES, root_dir: nil)
    @app = app
    @max_bytes = max_bytes
    @root_dir = root_dir
  end

  def call(env)
    return @app.call(env) unless self.class.roster_route?(env)

    unless self.class.match?(env)
      status, headers, body = @app.call(env)
      return [status, self.class.no_store_headers(headers), body]
    end

    handle_upload_request(env)
  end

  private

  def handle_upload_request(env)
    if self.class.content_length_too_large?(env, max_bytes: @max_bytes)
      emit_instrumentation(
        status: 413,
        bytes_read: 0,
        tempfiles_created: 0,
        tempfiles_cleaned: 0,
        request_dir_cleaned: false,
        outcome_code: "content_length_exceeded"
      )
      return too_large_response
    end

    request_dir = nil
    lock_file = nil
    created_tempfiles = []
    bounded_input = nil
    previous_input = env["rack.input"]
    previous_factory = env[Rack::RACK_MULTIPART_TEMPFILE_FACTORY]
    status_for_metrics = nil
    outcome_code = "ok"

    if previous_input
      bounded_input = BoundedInput.new(previous_input, @max_bytes)
      env["rack.input"] = bounded_input
    end

    spool_root = @root_dir || RosterImports::TempSpool.root_dir
    env[Rack::RACK_MULTIPART_TEMPFILE_FACTORY] = lambda do |_filename, _content_type|
      request_dir, lock_file = RosterImports::TempSpool.create_request_dir(root_dir: spool_root) if request_dir.nil?
      tf = RosterImports::TempSpool.make_rack_tempfile(request_dir)
      created_tempfiles << tf
      tf
    end

    begin
      status, headers, body = @app.call(env)
      # Cover any trailing multipart epilogue bytes that Rack::Multipart stopped
      # reading at the closing boundary. The controller also drains before
      # mutating state so oversized epilogues never persist a preview.
      bounded_input.drain! if bounded_input && bounded_input.bytes_read.positive? && status < 400
      status_for_metrics = status
      if status == 400 && malformed_exception?(env["action_dispatch.exception"])
        outcome_code = "malformed_upload"
        malformed_upload_response
      else
        outcome_code = "malformed_upload" if status == 400
        [status, self.class.no_store_headers(headers), body]
      end
    rescue BodyTooLargeError
      status_for_metrics = 413
      outcome_code = "stream_limit_exceeded"
      too_large_response
    rescue Rack::BadRequest, ActionController::BadRequest, ActionDispatch::Http::Parameters::ParseError, EOFError, IOError
      status_for_metrics = 400
      outcome_code = "malformed_upload"
      malformed_upload_response
    rescue StandardError
      status_for_metrics = 500
      outcome_code = "unhandled_error"
      raise
    ensure
      env["rack.input"] = previous_input if previous_input
      if previous_factory
        env[Rack::RACK_MULTIPART_TEMPFILE_FACTORY] = previous_factory
      else
        env.delete(Rack::RACK_MULTIPART_TEMPFILE_FACTORY)
      end

      cleaned_count = cleanup_tempfiles(created_tempfiles, env[Rack::RACK_TEMPFILES])
      dir_cleaned = request_dir.present? && RosterImports::TempSpool.release_request_dir(request_dir, lock_file)

      emit_instrumentation(
        status: status_for_metrics || 500,
        bytes_read: bounded_input ? bounded_input.bytes_read : 0,
        tempfiles_created: created_tempfiles.size,
        tempfiles_cleaned: cleaned_count,
        request_dir_cleaned: dir_cleaned,
        outcome_code: outcome_code
      )
    end
  end

  def cleanup_tempfiles(created_tempfiles, rack_tempfiles)
    all = (Array(created_tempfiles) + Array(rack_tempfiles)).compact.uniq(&:object_id)
    cleaned = 0
    all.each do |tf|
      next unless tf.respond_to?(:close)

      tf.close unless tf.closed?
      tf.unlink if tf.respond_to?(:unlink) && tf.respond_to?(:path) && tf.path && File.exist?(tf.path)
      cleaned += 1
    rescue StandardError
      next
    end
    cleaned
  end

  def malformed_exception?(error)
    return false unless error

    error.is_a?(Rack::BadRequest) ||
      error.is_a?(ActionController::BadRequest) ||
      error.is_a?(ActionDispatch::Http::Parameters::ParseError) ||
      error.is_a?(EOFError) ||
      error.is_a?(IOError)
  end

  def emit_instrumentation(payload)
    ActiveSupport::Notifications.instrument("roster_import.upload_request", payload)
  rescue StandardError
    nil
  end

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

  def malformed_upload_response
    body = {
      error: "Upload was malformed or interrupted before parsing completed. Re-export as UTF-8 CSV and try again.",
      code: "malformed_upload"
    }.to_json
    [
      400,
      {
        "content-type" => "application/json",
        "cache-control" => "no-store, private",
        "pragma" => "no-cache"
      },
      [body]
    ]
  end
end

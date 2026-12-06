# frozen_string_literal: true

require "fileutils"
require "securerandom"
require "tempfile"
require "tmpdir"

module RosterImports
  # Manages bounded, private, request-scoped temp spooling for both Rack
  # multipart parser tempfiles and app CSV validation streams. Uses 0700
  # per-request directories with a kernel-released flock sentinel so active
  # uploads are never reaped while process-crash orphans (including Rack
  # multipart tempfiles) are recovered within the 1-hour ceiling.
  class TempSpool
    class InvalidFileError < StandardError
      attr_reader :code

      def initialize(message, code: "invalid_file")
        super(message)
        @code = code
      end
    end

    UTF8_BOM = "\xEF\xBB\xBF".b.freeze
    CHUNK_BYTES = 65_536
    LOCK_FILENAME = ".active.lock"

    def self.root_dir
      Rails.root.join("tmp", "roster_imports")
    end

    def self.create_request_dir(root_dir: self.root_dir)
      FileUtils.mkdir_p(root_dir, mode: 0o700)
      File.chmod(0o700, root_dir)
      request_dir = File.join(root_dir, "req-#{Time.current.to_i}-#{Process.pid}-#{SecureRandom.hex(8)}")
      creating_dir = Dir.mktmpdir("creating-", root_dir)
      lock_path = File.join(creating_dir, LOCK_FILENAME)
      lock_file = File.open(lock_path, File::RDWR | File::CREAT | File::EXCL, 0o600)
      raise IOError, "Could not lock roster request spool" unless lock_file.flock(File::LOCK_EX)

      # Publish a request directory only after its sentinel is locked.
      File.rename(creating_dir, request_dir)
      [request_dir, lock_file]
    rescue StandardError
      release_request_dir(creating_dir, lock_file)
      raise
    end

    def self.release_request_dir(request_dir, lock_file = nil)
      return false unless request_dir

      FileUtils.rm_rf(request_dir)
      !File.exist?(request_dir)
    rescue SystemCallError
      false
    ensure
      lock_file.close if lock_file && !lock_file.closed?
    end

    # Official Rack multipart tempfile factory target. Deliberately ignores
    # user-supplied filename and content_type so raw filenames never touch disk.
    def self.make_rack_tempfile(request_dir)
      tf = Tempfile.new(["part-", ".bin"], request_dir, binmode: true)
      File.chmod(0o600, tf.path) if tf.path && File.exist?(tf.path)
      tf
    end

    def self.with_request_file(uploaded_file, max_bytes: Config::MAX_FILE_BYTES, root_dir: self.root_dir)
      raise InvalidFileError.new("Please select a UTF-8 CSV file to preview.", code: "file_missing") if uploaded_file.nil?

      request_dir, lock_file = create_request_dir(root_dir: root_dir)
      spool_path = File.join(request_dir, "upload.csv")

      source_io = extract_io(uploaded_file)
      spool_and_validate_utf8!(source_io, spool_path, max_bytes: max_bytes)

      File.open(spool_path, "r:UTF-8") do |io|
        yield io
      end
    ensure
      cleanup_uploaded_tempfile(uploaded_file)
      release_request_dir(request_dir, lock_file)
    end

    def self.cleanup_uploaded_tempfile(uploaded_file)
      tf = if uploaded_file.respond_to?(:tempfile)
        uploaded_file.tempfile
      elsif uploaded_file.is_a?(Tempfile)
        uploaded_file
      end
      return unless tf

      tf.close unless tf.closed?
      tf.unlink if tf.respond_to?(:unlink) && tf.respond_to?(:path) && tf.path && File.exist?(tf.path)
    rescue StandardError
      nil
    end

    class << self
      private

      def extract_io(uploaded_file)
        if uploaded_file.respond_to?(:tempfile) && uploaded_file.tempfile
          uploaded_file.tempfile
        elsif uploaded_file.respond_to?(:read)
          uploaded_file
        else
          raise InvalidFileError.new("Uploaded file could not be read.", code: "file_unreadable")
        end
      end

      def spool_and_validate_utf8!(source_io, spool_path, max_bytes:)
        source_io.rewind if source_io.respond_to?(:rewind)
        total_bytes = 0
        first_chunk = true
        binary_chunks = +"".b

        File.open(spool_path, File::WRONLY | File::CREAT | File::EXCL | File::BINARY, 0o600) do |dest|
          dest.binmode
          while (chunk = source_io.read(CHUNK_BYTES))
            chunk = chunk.b
            total_bytes += chunk.bytesize
            if total_bytes > max_bytes
              raise InvalidFileError.new(
                "CSV file exceeds the #{max_bytes / (1024 * 1024)} MiB limit. Split the export or remove unused columns and try again.",
                code: "file_too_large"
              )
            end

            if first_chunk
              first_chunk = false
              chunk = chunk.byteslice(UTF8_BOM.bytesize..) if chunk.start_with?(UTF8_BOM)
            end

            binary_chunks << chunk
            dest.write(chunk)
          end
        end

        if total_bytes.zero? || binary_chunks.strip.empty?
          raise InvalidFileError.new("CSV file is empty.", code: "file_empty")
        end

        utf8_check = binary_chunks.dup.force_encoding(Encoding::UTF_8)
        unless utf8_check.valid_encoding?
          raise InvalidFileError.new(
            "File is not valid UTF-8. Open it locally in Excel, Numbers, or LibreOffice and export as UTF-8 CSV.",
            code: "invalid_encoding"
          )
        end
      end
    end
  end
end

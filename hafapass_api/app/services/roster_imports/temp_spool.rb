# frozen_string_literal: true

require "fileutils"
require "securerandom"

module RosterImports
  # Manages bounded, private, request-scoped temp spooling for uploaded CSV files.
  # Guarantees cleanup of both the spool directory and any Rack/ActionDispatch upload
  # tempfile on success, validation failure, disconnect, or exception.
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

    def self.root_dir
      Rails.root.join("tmp", "roster_imports")
    end

    def self.with_request_file(uploaded_file, max_bytes: Config::MAX_FILE_BYTES, root_dir: self.root_dir)
      raise InvalidFileError.new("Please select a UTF-8 CSV file to preview.", code: "file_missing") if uploaded_file.nil?

      FileUtils.mkdir_p(root_dir, mode: 0o700)
      File.chmod(0o700, root_dir)
      request_dir = File.join(root_dir, "req-#{Time.current.to_i}-#{Process.pid}-#{SecureRandom.hex(8)}")
      FileUtils.mkdir_p(request_dir, mode: 0o700)
      spool_path = File.join(request_dir, "upload.csv")

      source_io = extract_io(uploaded_file)
      spool_and_validate_utf8!(source_io, spool_path, max_bytes: max_bytes)

      File.open(spool_path, "r:UTF-8") do |io|
        yield io
      end
    ensure
      cleanup_uploaded_tempfile(uploaded_file)
      FileUtils.rm_rf(request_dir) if request_dir && File.exist?(request_dir)
    end

    def self.cleanup_uploaded_tempfile(uploaded_file)
      return unless uploaded_file.respond_to?(:tempfile)

      tf = uploaded_file.tempfile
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

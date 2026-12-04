# frozen_string_literal: true

require "fileutils"

module RosterImports
  # Reaps orphaned private request-scoped temp directories left behind by a
  # process crash or abrupt disconnect. Never logs filenames or file contents.
  class OrphanTempReaper
    Result = Data.define(:scanned, :reaped)

    def self.call(at: Time.current, max_age: Config::ORPHAN_TEMP_MAX_AGE, root_dir: TempSpool.root_dir)
      return Result.new(scanned: 0, reaped: 0) unless Dir.exist?(root_dir)

      cutoff = at - max_age
      scanned = 0
      reaped = 0

      Dir.children(root_dir).sort.each do |entry|
        next unless entry.start_with?("req-")

        full_path = File.join(root_dir, entry)
        scanned += 1
        stat = File.lstat(full_path)
        next if stat.mtime > cutoff

        FileUtils.rm_rf(full_path)
        reaped += 1
      rescue Errno::ENOENT
        next
      end

      Result.new(scanned: scanned, reaped: reaped)
    end
  end
end

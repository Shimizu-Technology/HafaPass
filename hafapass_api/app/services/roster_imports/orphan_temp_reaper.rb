# frozen_string_literal: true

require "fileutils"

module RosterImports
  # Reaps orphaned private request-scoped temp directories (including Rack
  # multipart parser orphans) left behind by a process crash or abrupt exit.
  # Never touches active uploads (protected by conservative age window +
  # kernel-released flock) or other routes' temp files, and never logs paths,
  # filenames, or file contents.
  class OrphanTempReaper
    Result = Data.define(:scanned, :reaped, :skipped_active)

    def self.call(at: Time.current, max_age: Config::ORPHAN_TEMP_MAX_AGE, root_dir: TempSpool.root_dir)
      return Result.new(scanned: 0, reaped: 0, skipped_active: 0) unless Dir.exist?(root_dir)

      cutoff = at - max_age
      scanned = 0
      reaped = 0
      skipped_active = 0

      Dir.children(root_dir).sort.each do |entry|
        next unless entry.start_with?("req-")

        full_path = File.join(root_dir, entry)
        scanned += 1
        next unless File.directory?(full_path)

        if active_lock?(full_path)
          skipped_active += 1
          next
        end

        newest_mtime = newest_entry_mtime(full_path)
        if newest_mtime > cutoff
          skipped_active += 1
          next
        end

        FileUtils.rm_rf(full_path)
        reaped += 1
      rescue Errno::ENOENT
        next
      end

      Result.new(scanned: scanned, reaped: reaped, skipped_active: skipped_active)
    end

    class << self
      private

      def active_lock?(dir_path)
        lock_path = File.join(dir_path, TempSpool::LOCK_FILENAME)
        return false unless File.exist?(lock_path)

        File.open(lock_path, File::RDONLY) do |f|
          acquired = f.flock(File::LOCK_EX | File::LOCK_NB)
          if acquired
            f.flock(File::LOCK_UN)
            false
          else
            true
          end
        end
      rescue Errno::ENOENT
        false
      rescue StandardError
        true
      end

      def newest_entry_mtime(dir_path)
        newest = File.lstat(dir_path).mtime
        Dir.children(dir_path).each do |child|
          child_mtime = File.lstat(File.join(dir_path, child)).mtime
          newest = child_mtime if child_mtime > newest
        rescue Errno::ENOENT
          next
        end
        newest
      end
    end
  end
end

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

    # Puma uses this only when jobs run in a separate process or service.
    # Run at boot as well as on the interval so web restarts recover old spools.
    def self.start_web_sweeper
      Thread.new do
        loop do
          begin
            Rails.application.executor.wrap { ReapRosterImportTempFilesJob.perform_now }
          rescue StandardError
            Rails.logger.error("[RosterImportTempReaper] web_sweep_failed")
          end
          sleep 10.minutes
        end
      end
    end

    def self.call(at: Time.current, max_age: Config::ORPHAN_TEMP_MAX_AGE, root_dir: TempSpool.root_dir)
      return Result.new(scanned: 0, reaped: 0, skipped_active: 0) unless Dir.exist?(root_dir)

      cutoff = at - max_age
      scanned = 0
      reaped = 0
      skipped_active = 0

      Dir.children(root_dir).sort.each do |entry|
        next unless entry.start_with?("req-", "creating-")

        full_path = File.join(root_dir, entry)
        scanned += 1
        next unless File.directory?(full_path)

        case reap_if_stale(full_path, cutoff)
        when :reaped then reaped += 1
        when :skipped
          skipped_active += 1
        end
      rescue Errno::ENOENT
        next
      end

      Result.new(scanned: scanned, reaped: reaped, skipped_active: skipped_active)
    end

    class << self
      private

      def reap_if_stale(dir_path, cutoff)
        return :skipped if newest_entry_mtime(dir_path) > cutoff

        lock_path = File.join(dir_path, TempSpool::LOCK_FILENAME)
        File.open(lock_path, File::RDONLY) do |lock|
          return :skipped unless lock.flock(File::LOCK_EX | File::LOCK_NB)

          reap_dir(dir_path)
        end
      rescue Errno::ENOENT
        # A process may have stopped before it created a sentinel. Once a
        # request directory has a sentinel, its creator can never reuse it.
        reap_dir(dir_path) if File.directory?(dir_path) && newest_entry_mtime(dir_path) <= cutoff
      end

      def reap_dir(dir_path)
        FileUtils.rm_r(dir_path)
        :reaped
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

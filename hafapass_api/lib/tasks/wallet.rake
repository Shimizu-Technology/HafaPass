# frozen_string_literal: true

namespace :wallet do
  desc "Fan out wallet pass refreshes for events with saved passes (optional EVENT_IDS=1,2 LOCALES=ja DRY_RUN=true|false)"
  task refresh_passes: :environment do
    result = Wallet::PassRefresh.from_env.call
    mode = result.dry_run ? "DRY RUN (no jobs enqueued)" : "ENQUEUED"
    scope_label = [
      result.event_ids ? "event_ids=#{result.event_ids.join(',')}" : "event_ids=all",
      result.locales ? "locales=#{result.locales.join(',')}" : "locales=all"
    ].join(" ")
    puts "wallet:refresh_passes #{mode} #{scope_label}"
    result.matched_event_ids.each do |event_id|
      puts "  event_id=#{event_id} passes=#{result.pass_counts[event_id]}"
    end
    puts "matched_events=#{result.matched_event_ids.size} matched_passes=#{result.total_passes} enqueued_events=#{result.enqueued_event_ids.size}"
  rescue Wallet::PassRefresh::InvalidOptionError => e
    abort "wallet:refresh_passes: #{e.message}"
  end
end

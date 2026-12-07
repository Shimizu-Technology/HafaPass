# frozen_string_literal: true

namespace :translations do
  desc "Machine translate public events and ticket types missing target locale coverage (supports LOCALES, EVENT_IDS, LIMIT, DRY_RUN=true)"
  task backfill: :environment do
    TranslationBackfill.new(env: ENV, output: $stdout).run
  rescue TranslationBackfill::AbortError => e
    abort e.message
  end

  desc "Count events and ticket types by translation status"
  task status: :environment do
    [Event, TicketType].each do |model|
      counts = model.group(:translation_status).count
      puts "#{model.name}: #{counts.sort.map { |status, count| "#{status} #{count}" }.join(', ')}"
    end
  end
end

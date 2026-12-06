# frozen_string_literal: true

namespace :registration_classification do
  desc "Reconcile a bounded batch of registration event IDs and stock history"
  task backfill: :environment do
    after_id = Integer(ENV.fetch("AFTER_EVENT_ID", "0"), 10)
    limit = Integer(ENV.fetch("BATCH_SIZE", "100"), 10)
    abort "AFTER_EVENT_ID must be nonnegative and BATCH_SIZE must be 1–500" unless after_id >= 0 && (1..500).cover?(limit)

    RegistrationStockHistory.backfill!(after_event_id: after_id, limit: limit) do |id|
      puts "Processed event #{id}"
    end
  end

  desc "Record reviewed zero-stock evidence for one legacy event or ticket type"
  task record_unused: :environment do
    event_id = Integer(ENV.fetch("EVENT_ID"), 10)
    type_id = Integer(ENV.fetch("TICKET_TYPE_ID"), 10) if ENV["TICKET_TYPE_ID"].present?
    audit = RegistrationStockHistory.record_unused!(event_id: event_id, ticket_type_id: type_id,
      evidence: ENV.fetch("EVIDENCE_REFERENCE"))
    puts "Recorded zero-stock evidence in audit #{audit.id}"
  end
end

require "rails_helper"

RSpec.describe "Deletion path inventory" do
  # Every destructive call in app/jobs and app/services is classified here.
  # A new call, even in an already reviewed file, must add a guard or a reason.
  PATHS = {
    "jobs/runtime_retention_job.rb" => [
      [/RuntimeThrottleBucket.*\.delete_all/, 1, "exempt: expired rate-limit bucket"],
      [/RuntimeExecution.*\.delete_all/, 1, "exempt: expired runtime metrics"],
      [/expired_waiting_room_entries.*\.delete_all/, 1, "exempt: expired queue metadata, preserves orders and audits"],
      [/expired\.where\(id: ids\)\.delete_all/, 1, "guarded by retention advisory, ticket and prompt locks, with unconsumed, expiry and hold rechecks"],
      [/WebhookRejectionCount.*\.delete_all/, 1, "exempt: expired rejected-webhook counters (no payload, no personal data)"]
    ],
    "jobs/data_retention_purge_job.rb" => [
      [/record\.destroy!/, 1, "guarded under record lock by RetentionGuard"]
    ],
    "jobs/purge_marketplace_analytics_job.rb" => [
      [/event\.destroy!/, 1, "guarded under event lock by RetentionGuard"]
    ],
    "jobs/organizer_sales_export_job.rb" => [
      [/S3Service\.delete_private_export!/, 1, "guarded by retention advisory lock and RetentionGuard"]
    ],
    "jobs/organizer_sales_export_cleanup_job.rb" => [
      [/S3Service\.delete_private_export!/, 1, "guarded by row and retention advisory locks"]
    ],
    "jobs/organizer_sales_export_orphan_sweep_job.rb" => [
      [/S3Service\.delete_private_export!/, 1, "guarded by per-object hold recheck and advisory lock"]
    ],
    "jobs/translate_record_job.rb" => [
      [/merged\.delete\(/, 1, "exempt: removes an in-memory translation key"]
    ],
    "services/email_preferences.rb" => [
      [/MarketingUnsubscribe.*\.delete_all/, 1, "exempt: explicit scope consent replaces current suppression under preference lock; append-only withdrawal evidence remains"]
    ],
    "services/data_retention.rb" => [
      [/child\.delete\b/, 1, "guarded under child lock by RetentionGuard"],
      [/order\.delete\b/, 1, "guarded under order lock by RetentionGuard"],
      [/RosterParticipantAlias\.where\(roster_participant_id: record\.id\)\.delete_all/, 1, "guarded by ensure_destructive_enabled!, LegalHold.with_retention_lock, and RetentionGuard under ranked org/event/participant locks"]
    ],
    "services/admissions/manifest_pruner.rb" => [
      [/AdmissionManifest\.connection\.delete\(/, 1, "guarded by LegalHold.with_retention_lock, retention window, latest/device/action/recovery exclusions, and SKIP LOCKED"]
    ],
    "services/admissions/legacy_id_prompt.rb" => [
      [/prompt\.destroy!/, 1, "guarded by the ticket lock and nonblocking retention advisory lock; checks holds for expired and no-longer-required unconsumed prompts"]
    ],
    "services/privacy_request_processor.rb" => [
      [/pass\.destroy!/, 1, "guarded under pass lock by RetentionGuard"],
      [/record\.delete\b/, 1, "guarded under record lock by RetentionGuard"]
    ],
    "services/privacy_external_cleanup_settler.rb" => [
      [/S3Service\.delete_upload!/, 1, "guarded by case authorization, hold scope, deletion switches, lease ownership, and exact bound keys under LegalHold.with_retention_lock before releasing locks for network I/O"],
      [/locked_upload\.destroy!/, 1, "guarded under LegalHold.with_retention_lock, case, target, event, and upload locks with hold, switch, lease, and exact-match rechecks"]
    ],
    "services/s3_service.rb" => [
      [/\.delete_object\b/, 4, "storage primitive: callers own guard; pending upload has lifecycle TTL; delete markers are removed by version only after S3 lists no data version of the exact key"]
    ],
    "services/inventory_allocation_manager.rb" => [
      [/@allocation\.destroy\b/, 1, "exempt: unused organizer hold after locked checks for issues, draws, and guest assignments, with deletion audit"]
    ],
    "services/sponsors/package_manager.rb" => [
      [/@lines\.fetch\(hold\.id\)\.destroy!/, 1, "exempt: audited organizer unlink under package and allocation locks, preserving the underlying hold"],
      [/entry\.destroy!/, 1, "exempt: audited organizer cancellation of an unredeemed assignment under the guest and package locks"]
    ],
    "services/seating/configuration_activator.rb" => [
      [/event_seats\.destroy_all/, 1, "exempt: unsold draft seats after history check"],
      [/existing\.destroy!/, 1, "exempt: unsold draft configuration after history check"]
    ],
    "services/wallet/pass_sync.rb" => [
      [/apple_wallet_registrations.*\.delete_all/, 1, "exempt: provider confirmed dead push tokens"]
    ],
    "services/commerce/refund_creator.rb" => [
      [/@cash_return_evidence\.delete/, 1, "exempt: removes an in-memory field"]
    ],
    "services/connected_accounts/manager.rb" => [
      [/values\.delete/, 2, "exempt: removes in-memory form fields"],
      [/\.to_s\.delete/, 1, "exempt: normalizes an in-memory bank account string"],
      [/allowed\.delete/, 1, "exempt: removes in-memory form field"]
    ],
    "services/organizer_tax_information_updater.rb" => [
      [/values\.delete/, 1, "exempt: removes in-memory form field"]
    ],
    "services/ticket_pdf_generator.rb" => [
      [/tempfile&\.unlink/, 1, "exempt: removes a task-owned temporary PDF file"]
    ],
    "services/operations/postgres_throttle_store.rb" => [
      [/RuntimeThrottleBucket.*\.delete_all/, 2, "exempt: expired or reset rate-limit buckets"]
    ],
    "services/operations/synthetic_data_purge.rb" => [
      [/statement\("TRUNCATE"/, 1, "exempt: explicit pre-launch synthetic-only reset"],
      [/User\.where.*\.delete_all/, 1, "exempt: explicit pre-launch synthetic-only reset"],
      [/connection\.delete\(/, 2, "exempt: explicit pre-launch synthetic-only reset"]
    ],
    "services/roster_imports/temp_spool.rb" => [
      [/tf\.unlink\b/, 1, "exempt: removes request-owned Rack upload tempfile in ensure block"]
    ],
    "services/roster_imports/purger.rb" => [
      [/RosterImportRow\.where.*\.delete_all/, 2, "guarded by ROSTER_IMPORT_PURGE_ENABLED, LegalHold.with_retention_lock, org/event locks, and legal hold check"],
      [/RosterImportPreview\.where.*\.delete_all/, 1, "guarded by ROSTER_IMPORT_PURGE_ENABLED, LegalHold.with_retention_lock, org/event locks, and event deadline check"]
    ],
    "services/roster_imports/individual_eraser.rb" => [
      [/row_scope\.where\(id: target_row_ids\)\.delete_all/, 1, "guarded by verified deletion PrivacyRequest, exact event-scoped alias group, and legal hold checks under retention, case, organization, event, preview, and row locks"],
      [/RosterParticipantAlias\.where\(roster_participant_id: target_participant\.id\)\.delete_all/, 1, "guarded by verified deletion PrivacyRequest, exact event-scoped alias group, and legal hold checks under retention, case, organization, event, and participant locks"],
      [/RosterParticipant\.where\(id: target_participant\.id\)\.delete_all/, 1, "guarded by verified deletion PrivacyRequest, exact event-scoped alias group, and legal hold checks under retention, case, organization, event, and participant locks"]
    ],
    "services/roster_imports/preview_builder.rb" => [
      [/RosterImportRow\.where\(roster_import_preview_id: prior\.id\)\.delete_all/, 1, "guarded by LegalHold.with_retention_lock, rechecked manage_attendees permission, legal hold check, and active-run exclusion under org/event/preview locks"]
    ],
    "services/roster_imports/restore_reconciliation.rb" => [
      [/target_rows\.delete_all/, 1, "guarded by validated authoritative restore evidence, exact scope, retention, case, organization, event, preview and row locks and legal hold checks"],
      [/RosterParticipantAlias\.where\(roster_participant_id: pids\)\.delete_all/, 1, "guarded by validated authoritative restore evidence, exact scope, retention, case, organization, event, and participant locks and legal hold checks"],
      [/target_participants\.delete_all/, 1, "guarded by validated authoritative restore evidence, exact scope, retention, case, organization, event, and participant locks and legal hold checks"]
    ],
    "services/roster_imports/preview_discarder.rb" => [
      [/locked_preview\.rows\.delete_all/, 1, "guarded by LegalHold.with_retention_lock, rechecked manage_attendees permission, legal hold check, and active-preview check under org/event/preview locks"]
    ]
  }.freeze

  it "accounts for every row or S3 deletion call with a guard or explicit exemption" do
    candidate = /\.(?:delete(?:_all|_object|_upload!|_private_export!)?|destroy(?:_all|!)?|unlink)(?![[:alnum:]_])|statement\("TRUNCATE"/
    actual = Rails.root.glob("app/{jobs,services}/**/*.rb").flat_map do |file|
      relative = file.relative_path_from(Rails.root.join("app")).to_s
      File.readlines(file).filter_map do |line|
        [relative, line.strip] if line.match?(candidate) && !line.lstrip.start_with?("#")
      end
    end
    expected = PATHS.flat_map do |file, entries|
      entries.flat_map do |pattern, count, reason|
        expect(reason).to match(/\A(?:guarded|exempt|storage primitive)/)
        matches = actual.select { |path, line| path == file && line.match?(pattern) }
        expect(matches.size).to eq(count), "#{file} #{pattern} changed; review its deletion guard"
        matches
      end
    end
    expect(actual.sort).to eq(expected.sort)
  end
end

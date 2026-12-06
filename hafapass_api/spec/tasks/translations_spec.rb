# frozen_string_literal: true

require "rails_helper"
require "rake"

RSpec.describe "translations:backfill" do
  let(:service) { instance_double(GtTranslationService) }
  let(:gt_calls) { [] }

  def fake_translations(fields, locales, prefix: nil)
    fields.transform_values { |text| Array(locales).index_with { |locale| "[#{prefix}#{locale}] #{text}" } }
  end

  def mark_translated!(record, locales:, status: "translated", prefix: nil)
    snapshot = record.translatable_field_names.each_with_object({}) do |field, hash|
      text = record[field].to_s
      next if text.blank?

      hash[field] = Array(locales).index_with { |locale| "[#{prefix}#{locale}] #{text}" }
        .merge(Translatable::DIGEST_KEY => Translatable.digest(text))
    end
    record.update_columns(translations: snapshot, translation_status: status)
  end

  def run_backfill(env_overrides = {})
    env = ENV.to_h.except("LOCALES", "EVENT_IDS", "LIMIT", "DRY_RUN").merge(env_overrides.transform_keys(&:to_s))
    stub_const("ENV", env)
    Rake::Task["translations:backfill"].execute
  end

  before do
    Rails.application.load_tasks unless Rake::Task.task_defined?("translations:backfill")
    allow(GtTranslationService).to receive(:new).and_return(service)
    allow(service).to receive(:translate) do |fields, context:, locales:|
      gt_calls << { fields: fields, context: context, locales: locales }
      fake_translations(fields, locales)
    end
  end

  describe "pending recovery and eligibility (T1 contracts)" do
    before { with_gt_credentials }

    it "recovers stale pending records (including nil requested_at) and leaves fresh pending records alone" do
      stale = create(:event, :published)
      nil_requested = create(:event, :published)
      recent = create(:event, :published)
      stale_type = create(:ticket_type, event: stale)

      [stale, stale_type].each do |record|
        record.update_columns(translation_status: "pending", translation_requested_at: Translatable::STUCK_PENDING_AFTER.ago - 1.minute)
      end
      nil_requested.update_columns(translation_status: "pending", translation_requested_at: nil)
      recent.update_columns(translation_status: "pending", translation_requested_at: 1.minute.ago)

      expect { run_backfill }.to output(/Done\./).to_stdout

      expect(stale.reload.translation_status).to eq("translated")
      expect(stale_type.reload.translation_status).to eq("translated")
      expect(nil_requested.reload.translation_status).to eq("translated")
      expect(recent.reload.translation_status).to eq("pending")
    end

    it "skips events and ticket types outside the dispatch allowlist or without targets" do
      no_targets = create(:event, :published)
      excluded = create(:event, :published)
      excluded_type = create(:ticket_type, event: excluded)
      no_targets_type = create(:ticket_type, event: no_targets)
      stub_const("ENV", ENV.to_h.merge("HAFAPASS_MACHINE_TRANSLATION_EVENT_IDS" => no_targets.id.to_s))
      records = [excluded, excluded_type, no_targets, no_targets_type]
      records.each { |record| record.update_column(:translation_status, "untranslated") }
      allow(AppLocale).to receive(:machine_translation_targets).and_call_original
      allow(AppLocale).to receive(:machine_translation_targets).with(no_targets.id).and_return([])

      expect { run_backfill }.to output(/Done\./).to_stdout

      expect(records.map { |record| record.reload.translation_status }).to all(eq("untranslated"))
      expect(gt_calls).to be_empty
    end

    it "recovers a stalled ticket translation after an unrelated edit" do
      ticket_type = create(:ticket_type, event: create(:event, :published))
      requested_at = (Translatable::STUCK_PENDING_AFTER.ago - 1.minute).change(usec: 0)
      ticket_type.update_columns(translation_status: "pending", translation_requested_at: requested_at)
      ticket_type.update!(quantity_available: ticket_type.quantity_available + 1)

      expect(ticket_type.reload.updated_at).to be > requested_at
      expect(ticket_type.translation_requested_at).to eq(requested_at)
      expect { run_backfill }.to output(/Done\./).to_stdout
      expect(ticket_type.reload.translation_status).to eq("translated")
    end
  end

  describe "locale-coverage-aware backfill" do
    before do
      with_gt_credentials
      with_locales_enabled(%w[en ja], machine_translation: true)
    end

    it "re-translates English edits on previously translated records, including edits made while ineligible" do
      event = create(:event, :published, title: "Original Fiesta", short_description: "By the bay", description: "")
      mark_translated!(event, locales: ["ja"])

      # Edit while ineligible (policy hold): status stays "translated" with stale digest.
      event.update!(policy_hold_at: Time.current, policy_hold_scope: "sales", policy_hold_reason: "Review")
      event.update!(title: "Updated Fiesta")
      event.update!(policy_hold_at: nil, policy_hold_scope: nil, policy_hold_reason: nil)
      event.update_column(:translation_status, "translated")

      expect(event.reload.translation_status).to eq("translated")
      expect(event.translation_complete?(locales: ["ja"])).to be(false)

      expect { run_backfill("LOCALES" => "ja") }.to output(/Event##{event.id} translated.*Done\./m).to_stdout

      expect(event.reload.translation_status).to eq("translated")
      expect(event.translations["title"]).to include("ja" => "[ja] Updated Fiesta", "_digest" => Translatable.digest("Updated Fiesta"))
      expect(gt_calls).to eq([{ fields: { "title" => "Updated Fiesta" }, context: Event.translation_context, locales: ["ja"] }])
    end

    it "retries same-source failed, unavailable, and stuck pending records" do
      failed = create(:event, :published, title: "Failed Fiesta", short_description: "", description: "")
      unavailable = create(:event, :published, title: "Unavailable Fiesta", short_description: "", description: "")
      stuck = create(:event, :published, title: "Stuck Fiesta", short_description: "", description: "")
      failed.update_columns(translation_status: "failed", translations: {})
      unavailable.update_columns(translation_status: "unavailable", translations: {})
      stuck.update_columns(translation_status: "pending", translation_requested_at: Translatable::STUCK_PENDING_AFTER.ago - 5.minutes, translations: {})

      expect { run_backfill("LOCALES" => "ja") }.to output(/Done\./).to_stdout

      [failed, unavailable, stuck].each do |record|
        expect(record.reload.translation_status).to eq("translated")
        expect(record.translations["title"]["ja"]).to eq("[ja] #{record.title}")
      end
    end

    it "backfills newly published events and newly public ticket types" do
      with_gt_credentials(machine_translation: false)
      event = create(:event, status: :draft, title: "Soon Public", short_description: "", description: "")
      hidden_ticket = create(:ticket_type, event: event, name: "Secret VIP", description: "", visibility: "hidden")

      event.update!(status: :published, published_at: Time.current)
      hidden_ticket.update!(visibility: "public")

      with_gt_credentials(machine_translation: true)
      with_locales_enabled(%w[en ja], machine_translation: true)

      expect { run_backfill("LOCALES" => "ja") }.to output(/Done\./).to_stdout

      expect(event.reload.translations["title"]["ja"]).to eq("[ja] Soon Public")
      expect(hidden_ticket.reload.translations["name"]["ja"]).to eq("[ja] Secret VIP")
    end

    it "adds a second locale (ko) without overwriting existing current or reviewed ja entries" do
      event = create(:event, :published, title: "Sunset Fiesta", short_description: "Bay music", description: "",
        supported_locales: %w[en ja], localized_content: { "ja" => { "title" => "Organizer JA Title" } })
      ticket = create(:ticket_type, event: event, name: "General Admission", description: "")
      mark_translated!(event, locales: ["ja"], prefix: "reviewed ")
      mark_translated!(ticket, locales: ["ja"], prefix: "reviewed ")

      with_locales_enabled(%w[en ja ko], machine_translation: true)

      expect { run_backfill("LOCALES" => "ko") }.to output(/Done\./).to_stdout

      expect(gt_calls.map { |call| call[:locales] }.uniq).to eq([["ko"]])
      expect(event.reload.translation_status).to eq("translated")
      expect(event.translations["title"]).to include("ja" => "[reviewed ja] Sunset Fiesta", "ko" => "[ko] Sunset Fiesta")
      expect(event.localized_content).to eq("ja" => { "title" => "Organizer JA Title" })
      expect(ticket.reload.translation_status).to eq("translated")
      expect(ticket.translations["name"]).to include("ja" => "[reviewed ja] General Admission", "ko" => "[ko] General Admission")
    end

    it "sends ONLY the requested LOCALES=ja outbound even when ko is also enabled, including for a ticket-only gap under an already-complete parent event" do
      with_locales_enabled(%w[en ja ko], machine_translation: true)

      parent_complete = create(:event, :published, title: "Already JA Event", short_description: "", description: "")
      mark_translated!(parent_complete, locales: ["ja"], status: "untranslated")
      ticket_gap = create(:ticket_type, event: parent_complete, name: "New GA Tier", description: "Front lawn")
      ticket_gap.update_columns(translations: {}, translation_status: "untranslated")

      incomplete_event = create(:event, :published, title: "Missing JA Event", short_description: "", description: "")
      incomplete_event.update_columns(translations: {}, translation_status: "untranslated")

      expect { run_backfill("LOCALES" => "ja") }.to output(/Done\./).to_stdout

      expect(gt_calls).to contain_exactly(
        { fields: { "name" => "New GA Tier", "description" => "Front lawn" }, context: TicketType.translation_context, locales: ["ja"] },
        { fields: { "title" => "Missing JA Event" }, context: Event.translation_context, locales: ["ja"] }
      )
      expect(gt_calls.flat_map { |call| call[:locales] }.uniq).to eq(["ja"])
      expect(ticket_gap.reload.translations["name"]).to include("ja" => "[ja] New GA Tier")
      expect(ticket_gap.translations["name"]).not_to have_key("ko")
      expect(ticket_gap.translation_status).to eq("untranslated")
      expect(incomplete_event.reload.translations["title"]).to include("ja" => "[ja] Missing JA Event")
      expect(incomplete_event.translations["title"]).not_to have_key("ko")
      expect(incomplete_event.translation_status).to eq("untranslated")
    end

    it "scopes BOTH Event and TicketType rows with EVENT_IDS" do
      event_a = create(:event, :published, title: "Event A", short_description: "", description: "")
      ticket_a = create(:ticket_type, event: event_a, name: "Ticket A", description: "")
      event_b = create(:event, :published, title: "Event B", short_description: "", description: "")
      ticket_b = create(:ticket_type, event: event_b, name: "Ticket B", description: "")
      [event_a, ticket_a, event_b, ticket_b].each { |r| r.update_columns(translations: {}, translation_status: "untranslated") }

      expect { run_backfill("LOCALES" => "ja", "EVENT_IDS" => event_a.id.to_s) }.to output(/Done\./).to_stdout

      expect(event_a.reload.translation_status).to eq("translated")
      expect(ticket_a.reload.translation_status).to eq("translated")
      expect(event_b.reload.translation_status).to eq("untranslated")
      expect(ticket_b.reload.translation_status).to eq("untranslated")
    end

    it "counts LIMIT as eligible incomplete event units AFTER eligibility and coverage filtering (including ticket-only gaps)" do
      draft = create(:event, status: :draft, title: "Draft Event", short_description: "", description: "")
      complete_event = create(:event, :published, title: "Complete Event", short_description: "", description: "")
      complete_ticket = create(:ticket_type, event: complete_event, name: "Complete Ticket", description: "")
      mark_translated!(complete_event, locales: ["ja"])
      mark_translated!(complete_ticket, locales: ["ja"])

      ticket_gap_event = create(:event, :published, title: "Parent Complete", short_description: "", description: "")
      mark_translated!(ticket_gap_event, locales: ["ja"])
      gap_ticket = create(:ticket_type, event: ticket_gap_event, name: "Gap Ticket", description: "")
      gap_ticket.update_columns(translations: {}, translation_status: "untranslated")
      hidden_ticket = create(:ticket_type, event: ticket_gap_event, name: "Hidden Ticket", description: "", visibility: "hidden")
      hidden_ticket.update_columns(translations: {}, translation_status: "untranslated")

      second_incomplete = create(:event, :published, title: "Second Incomplete", short_description: "", description: "")
      second_incomplete_ticket = create(:ticket_type, event: second_incomplete, name: "Second Ticket", description: "")
      third_incomplete = create(:event, :published, title: "Third Incomplete", short_description: "", description: "")
      [second_incomplete, second_incomplete_ticket, third_incomplete].each do |record|
        record.update_columns(translations: {}, translation_status: "untranslated")
      end

      expect { run_backfill("LOCALES" => "ja", "LIMIT" => "2") }.to output(/Selected: 2 event unit\(s\), 3 record\(s\).*Done\./m).to_stdout

      expect(draft.reload.translation_status).to eq("untranslated")
      expect(gap_ticket.reload.translation_status).to eq("translated")
      expect(hidden_ticket.reload.translation_status).to eq("untranslated")
      expect(second_incomplete.reload.translation_status).to eq("translated")
      expect(second_incomplete_ticket.reload.translation_status).to eq("translated")
      expect(third_incomplete.reload.translation_status).to eq("untranslated")
    end

    it "supports dark-launch preview locales for explicitly allowlisted events" do
      with_locales_enabled(%w[en], machine_translation: true)
      rehearsal = create(:event, :published, title: "Rehearsal Fiesta", short_description: "", description: "")
      other = create(:event, :published, title: "Other Fiesta", short_description: "", description: "")
      [rehearsal, other].each { |r| r.update_columns(translations: {}, translation_status: "untranslated") }

      expect {
        run_backfill(
          "HAFAPASS_LOCALE_PREVIEW_LOCALES" => "ja",
          "HAFAPASS_MACHINE_TRANSLATION_EVENT_IDS" => rehearsal.id.to_s,
          "LOCALES" => "ja"
        )
      }.to output(/Event##{rehearsal.id} translated.*Done\./m).to_stdout

      expect(rehearsal.reload.translations["title"]["ja"]).to eq("[ja] Rehearsal Fiesta")
      expect(other.reload.translations).to be_empty
    end
  end

  describe "DRY_RUN=true" do
    it "issues zero HTTP requests and zero DB writes offline without GT credentials and with HAFAPASS_MACHINE_TRANSLATION=false" do
      with_locales_enabled(%w[en ja], machine_translation: false)
      event = create(:event, :published, title: "Sunset Fiesta", short_description: "Contact host@example.com", description: "")
      ticket = create(:ticket_type, event: event, name: "VIP Pass", description: "Front row")
      complete_event = create(:event, :published, title: "Done Event", short_description: "", description: "")
      mark_translated!(complete_event, locales: ["ja"])
      draft = create(:event, status: :draft, title: "Hidden Draft", short_description: "", description: "")

      sql_writes = []
      callback = lambda do |_name, _started, _finished, _unique_id, payload|
        sql = payload[:sql].to_s
        sql_writes << sql if sql.match?(/\A\s*(INSERT|UPDATE|DELETE)\b/i)
      end

      output = StringIO.new
      expect(GtTranslationService).not_to receive(:new)

      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
        env = ENV.to_h.except("GT_API_KEY", "GT_PROJECT_ID", "EVENT_IDS", "LIMIT")
          .merge("DRY_RUN" => "true", "LOCALES" => "ja")
        TranslationBackfill.new(env: env, output: output).run
      end

      text = output.string
      expect(sql_writes).to be_empty
      expect(gt_calls).to be_empty
      expect(text).to include("Mode: DRY RUN (no HTTP requests, no database writes)")
      expect(text).to include("Machine translation dispatch: disabled (HAFAPASS_MACHINE_TRANSLATION=false, GT credentials missing)")
      expect(text).to include("Target locales: ja")
      expect(text).to include("Eligible incomplete event units: 1")
      expect(text).to include("Eligible incomplete records: 2 (events: 1, ticket_types: 1)")
      # Missing pairs: event.title ("Sunset Fiesta"), ticket.name ("VIP Pass"), ticket.description ("Front row")
      # Excluded: event.short_description (contact details withheld), event.description (blank)
      expect(text).to include("Missing (locale, field) pairs: 3")
      expect(text).to include("Withheld contact-details fields: 1")
      expected_tokens = ("Sunset Fiesta".length / 4.0).ceil + ("VIP Pass".length / 4.0).ceil + ("Front row".length / 4.0).ceil
      expected_chars = "Sunset Fiesta".length + "VIP Pass".length + "Front row".length
      expect(text).to include("Estimated source tokens: #{expected_tokens} (#{expected_chars} chars)")
      expect(event.reload.translations).to be_empty
      expect(ticket.reload.translations).to be_empty
      expect(draft.reload.translations).to be_empty
    end

    it "accepts DRY_RUN=1 and respects LIMIT and EVENT_IDS" do
      with_locales_enabled(%w[en ja ko], machine_translation: false)
      event_a = create(:event, :published, title: "Alpha", short_description: "", description: "")
      event_b = create(:event, :published, title: "Beta", short_description: "", description: "")

      output = StringIO.new
      env = ENV.to_h.except("GT_API_KEY", "GT_PROJECT_ID").merge(
        "DRY_RUN" => "1",
        "LOCALES" => "ja,ko",
        "EVENT_IDS" => "#{event_a.id},#{event_b.id}",
        "LIMIT" => "1"
      )
      TranslationBackfill.new(env: env, output: output).run

      expect(output.string).to include("Eligible incomplete event units: 1")
      expect(output.string).to include("Missing (locale, field) pairs: 2")
      expect(gt_calls).to be_empty
    end

    it "supports offline dark-launch preview dry runs before enabling HAFAPASS_MACHINE_TRANSLATION" do
      with_locales_enabled(%w[en], machine_translation: false)
      rehearsal = create(:event, :published, title: "Rehearsal Gala", short_description: "", description: "")
      other = create(:event, :published, title: "Other Gala", short_description: "", description: "")

      output = StringIO.new
      env = ENV.to_h.except("GT_API_KEY", "GT_PROJECT_ID", "EVENT_IDS", "LIMIT").merge(
        "HAFAPASS_LOCALE_PREVIEW_LOCALES" => "ja",
        "HAFAPASS_MACHINE_TRANSLATION_EVENT_IDS" => rehearsal.id.to_s,
        "DRY_RUN" => "TRUE",
        "LOCALES" => "ja"
      )
      stub_const("ENV", env)
      TranslationBackfill.new(env: ENV, output: output).run

      expect(output.string).to include("Machine translation dispatch: disabled (HAFAPASS_MACHINE_TRANSLATION=false, GT credentials missing)")
      expect(output.string).to include("Eligible incomplete event units: 1")
      expect(output.string).to include("Missing (locale, field) pairs: 1")
      expect(rehearsal.reload.translations).to be_empty
      expect(other.reload.translations).to be_empty
      expect(gt_calls).to be_empty
    end
  end

  describe "error handling and input validation" do
    before do
      with_gt_credentials
      with_locales_enabled(%w[en ja], machine_translation: true)
    end

    it "aborts immediately on GtTranslationService::Unavailable without sending further records" do
      first = create(:event, :published, title: "First Event", short_description: "", description: "")
      second = create(:event, :published, title: "Second Event", short_description: "", description: "")
      [first, second].each { |r| r.update_columns(translations: {}, translation_status: "untranslated") }
      allow(service).to receive(:translate).and_raise(GtTranslationService::Unavailable, "HTTP 402")

      expect { run_backfill("LOCALES" => "ja") }
        .to raise_error(SystemExit)
        .and output(/Selected: 2 event unit\(s\)/).to_stdout
        .and output(/General Translation is unavailable/).to_stderr

      expect(service).to have_received(:translate).once
      expect(second.reload.translations).to be_empty
    end

    it "marks per-record TranslationError failures, continues remaining records, and exits non-zero" do
      first = create(:event, :published, title: "Bad Event", short_description: "", description: "")
      second = create(:event, :published, title: "Good Event", short_description: "", description: "")
      [first, second].each { |r| r.update_columns(translations: {}, translation_status: "untranslated") }
      allow(service).to receive(:translate) do |fields, locales:, **|
        raise GtTranslationService::TranslationError, "HTTP 503" if fields["title"] == "Bad Event"

        fake_translations(fields, locales)
      end

      expect { run_backfill("LOCALES" => "ja") }
        .to raise_error(SystemExit)
        .and output(/Event##{first.id} failed: HTTP 503.*Event##{second.id} translated/m).to_stdout
        .and output(/1 record\(s\) need translation/).to_stderr

      expect(first.reload.translation_status).to eq("failed")
      expect(second.reload.translation_status).to eq("translated")
    end

    it "rejects invalid LOCALES, EVENT_IDS, LIMIT, and DRY_RUN inputs fast" do
      event = create(:event, :published)

      [
        { "LOCALES" => "" },
        { "LOCALES" => "en" },
        { "LOCALES" => "fr" },
        { "LOCALES" => "ch" },
        { "LOCALES" => "ja," },
        { "LOCALES" => "ko" },
        { "EVENT_IDS" => "" },
        { "EVENT_IDS" => "abc" },
        { "EVENT_IDS" => "1,,2" },
        { "EVENT_IDS" => "0" },
        { "EVENT_IDS" => "-5" },
        { "LIMIT" => "" },
        { "LIMIT" => "0" },
        { "LIMIT" => "-1" },
        { "LIMIT" => "two" },
        { "DRY_RUN" => "ture" }
      ].each do |bad_env|
        expect { run_backfill(bad_env) }
          .to raise_error(SystemExit)
          .and output(/.+/).to_stderr
      end

      # Preview-only locale without HAFAPASS_MACHINE_TRANSLATION_EVENT_IDS
      with_locales_enabled(%w[en], machine_translation: true)
      expect {
        run_backfill("HAFAPASS_LOCALE_PREVIEW_LOCALES" => "ja", "LOCALES" => "ja")
      }.to raise_error(SystemExit).and output(/preview locales/).to_stderr

      # Preview-only locale with allowlist that does not cover explicitly selected EVENT_IDS
      other_event = create(:event, :published)
      expect {
        run_backfill(
          "HAFAPASS_LOCALE_PREVIEW_LOCALES" => "ja",
          "HAFAPASS_MACHINE_TRANSLATION_EVENT_IDS" => event.id.to_s,
          "LOCALES" => "ja",
          "EVENT_IDS" => other_event.id.to_s
        )
      }.to raise_error(SystemExit).and output(/not allowed target locales for selected event/).to_stderr

      expect(gt_calls).to be_empty
    end
  end
end

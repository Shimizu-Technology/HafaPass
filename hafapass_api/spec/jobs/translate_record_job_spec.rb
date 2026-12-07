require "rails_helper"

RSpec.describe TranslateRecordJob, type: :job do
  include ActiveJob::TestHelper

  let(:event) { create(:event, :published, title: "Sunset Fiesta", short_description: "Music by the bay", description: "") }
  let(:service) { instance_double(GtTranslationService) }

  def fake_translations(fields, locales = AppLocale::TRANSLATION_TARGETS, prefix: nil)
    fields.transform_values { |text| Array(locales).index_with { |locale| "[#{prefix}#{locale}] #{text}" } }
  end

  before do
    with_gt_credentials
    allow(GtTranslationService).to receive(:new).and_return(service)
    allow(service).to receive(:translate) { |fields, locales:, **| fake_translations(fields, locales) }
  end

  it "queues translation of only the changed organizer text after commit" do
    expect { event }.to have_enqueued_job(described_class)
      .with("Event", kind_of(Integer), match_array(%w[title short_description description]), false, anything, kind_of(Hash))
    expect(event.reload.translation_status).to eq("pending")

    expect { event.update!(max_capacity: 500) }.not_to have_enqueued_job(described_class)
    expect { event.update!(description: "Bring a chair") }
      .to have_enqueued_job(described_class).with("Event", event.id, %w[description], false, anything, kind_of(Hash))
  end

  it "stores translations with the source digest and marks the record translated" do
    described_class.perform_now("Event", event.id, nil, false)

    event.reload
    expect(event.translation_status).to eq("translated")
    expect(event.translations["title"]).to include("ko" => "[ko] Sunset Fiesta", "tl" => "[tl] Sunset Fiesta",
      "_digest" => Translatable.digest("Sunset Fiesta"))
    expect(event.translations).not_to have_key("description")
    expect(service).to have_received(:translate).with({ "title" => "Sunset Fiesta", "short_description" => "Music by the bay" },
      context: Event.translation_context, locales: ["ko"])
  end

  it "is idempotent: nothing is requested again unless forced" do
    described_class.perform_now("Event", event.id, nil, false)
    expect(service).to have_received(:translate).exactly(AppLocale::TRANSLATION_TARGETS.size).times

    described_class.perform_now("Event", event.id, nil, false)
    expect(service).to have_received(:translate).exactly(AppLocale::TRANSLATION_TARGETS.size).times

    described_class.perform_now("Event", event.id, nil, true)
    expect(service).to have_received(:translate).exactly(2 * AppLocale::TRANSLATION_TARGETS.size).times
  end

  it "requests only missing locales and keeps good locales a forced retranslation did not return" do
    allow(service).to receive(:translate) do |fields, locales:, **|
      locales == ["ja"] ? {} : fake_translations(fields, locales)
    end
    described_class.perform_now("Event", event.id, nil, false)
    expect(event.reload.translations["title"]).not_to have_key("ja")
    expect(event.translation_status).to eq("failed")

    allow(service).to receive(:translate) { |fields, locales:, **| fake_translations(fields, locales, prefix: "new ") }
    described_class.perform_now("Event", event.id, nil, false)
    expect(service).to have_received(:translate).exactly(AppLocale::TRANSLATION_TARGETS.size + 1).times
    expect(service).to have_received(:translate).with({ "title" => "Sunset Fiesta", "short_description" => "Music by the bay" }, context: anything, locales: ["ja"]).twice
    expect(event.reload.translations["title"]).to include("ja" => "[new ja] Sunset Fiesta", "ko" => "[ko] Sunset Fiesta")

    allow(service).to receive(:translate) { |fields, locales:, **| locales == ["ko"] ? {} : fake_translations(fields, locales, prefix: "forced ") }
    described_class.perform_now("Event", event.id, nil, true)
    expect(event.reload.translations["title"]).to include("ko" => "[ko] Sunset Fiesta", "ja" => "[forced ja] Sunset Fiesta")
    expect(event.translation_status).to eq("translated")
  end

  it "never stores a translation of English that changed while the request was in flight" do
    allow(service).to receive(:translate) do |fields, locales:, **|
      Event.where(id: event.id).update_all(title: "Renamed Fiesta")
      fake_translations(fields, locales)
    end

    described_class.perform_now("Event", event.id, %w[title], false)

    event.reload
    expect(event.translations).not_to have_key("title")
    expect(event.content_for("ko")[:title]).to eq("Renamed Fiesta")
  end

  it "retries service failures and marks the record failed when retries run out" do
    event
    allow(service).to receive(:translate).and_raise(GtTranslationService::TranslationError, "HTTP 503")

    perform_enqueued_jobs(only: described_class) { described_class.perform_later("Event", event.id, nil, false) }

    expect(service).to have_received(:translate).exactly(4).times
    expect(event.reload.translation_status).to eq("failed")
  end

  it "does not let a failed job overwrite a translation another job completed" do
    described_class.perform_now("Event", event.id, nil, false)
    job = described_class.new("Event", event.id, nil, true)

    job.settle("failed", GtTranslationService::TranslationError.new("late failure"))

    expect(event.reload.translation_status).to eq("translated")
  end

  it "records an out-of-credit service as unavailable without retrying" do
    event
    allow(service).to receive(:translate).and_raise(GtTranslationService::Unavailable, "HTTP 402")

    perform_enqueued_jobs(only: described_class) { described_class.perform_later("Event", event.id, nil, false) }

    expect(service).to have_received(:translate).once
    expect(event.reload.translation_status).to eq("unavailable")
  end

  it "translates ticket type names and descriptions" do
    ticket_type = create(:ticket_type, event: event, name: "General Admission", description: "Lawn seating")
    described_class.perform_now("TicketType", ticket_type.id, nil, false)

    expect(ticket_type.reload.content_for("ja")).to eq(name: "[ja] General Admission", description: "[ja] Lawn seating",
      machine_translated: true)
  end

  it "sends nothing for drafts and translates everything once the event is published" do
    draft = nil
    expect { draft = create(:event, title: "Private Fiesta") }.not_to have_enqueued_job(described_class)
    ticket_type = create(:ticket_type, event: draft, name: "VIP")
    expect(draft.reload.translation_status).to eq("untranslated")
    described_class.perform_now("Event", draft.id, nil, true)
    expect(service).not_to have_received(:translate)

    expect { draft.update!(status: :published, published_at: Time.current) }
      .to have_enqueued_job(described_class).with("Event", draft.id, match_array(Event::CONTENT_FIELDS), false, anything, kind_of(Hash))
      .and have_enqueued_job(described_class).with("TicketType", ticket_type.id, nil, false, anything, kind_of(Hash))
  end

  it "does not enqueue on published to completed when the event was already eligible" do
    ticket = create(:ticket_type, event: event)
    expect(ticket.machine_translation_eligible?).to be(true)
    expect { event.update!(status: :completed) }.not_to have_enqueued_job(described_class)
    expect(event.machine_translation_eligible?).to be(true)
  end

  it "is a no-op when the machine translation switch is off, even with credentials" do
    with_gt_credentials(machine_translation: false)
    expect { event.update!(title: "New title") }.not_to have_enqueued_job(described_class)
    event.update_column(:translation_status, "pending")

    described_class.perform_now("Event", event.id, nil, false)

    expect(service).not_to have_received(:translate)
    expect(event.reload.translation_status).to eq("untranslated")
  end

  it "settles a completed partial job as untranslated so backfill can recover missing fields" do
    described_class.perform_now("Event", event.id, %w[title], false)

    expect(event.reload.translation_status).to eq("untranslated")
    expect(event.translation_complete?).to be(false)

    described_class.perform_now("Event", event.id, nil, false)
    expect(event.reload.translation_status).to eq("translated")
  end

  it "requests and requires only enabled non-English locales" do
    with_locales_enabled(%w[en ko], machine_translation: true)

    described_class.perform_now("Event", event.id, nil, false)

    expect(service).to have_received(:translate).once.with(anything, context: anything, locales: ["ko"])
    expect(event.reload.translations["title"].keys).to contain_exactly("ko", "_digest")
    expect(event.machine_translation_current?("title")).to be(true)
    expect(event.translation_complete?).to be(true)
    expect(event.translation_status).to eq("translated")

    with_locales_enabled(%w[en ko ja], machine_translation: true)
    expect(event.machine_translation_current?("title")).to be(false)
    expect(event.translation_complete?).to be(false)
  end

  it "sends nothing to General Translation when only English is enabled" do
    with_locales_enabled(%w[en], machine_translation: true)
    described_class.perform_now("Event", event.id, nil, true)
    expect(service).not_to have_received(:translate)
  end

  it "ignores unknown classes and missing records" do
    expect { described_class.perform_now("User", 1, nil, false) }.not_to raise_error
    expect { described_class.perform_now("Event", 0, nil, false) }.not_to raise_error
    expect(service).not_to have_received(:translate)
  end

  it "finishes untouched fields while the newer job owns the edited field" do
    with_locales_enabled(%w[en ko ja], machine_translation: true)
    allow(service).to receive(:translate) do |fields, locales:, **|
      event.update!(title: "New public title") if locales == ["ko"]
      fake_translations(fields, locales)
    end
    described_class.perform_now("Event", event.id)
    expect(service).to have_received(:translate).once.with(hash_including("title" => "Sunset Fiesta"),
      context: Event.translation_context, locales: ["ko"])
    expect(service).to have_received(:translate).once.with({ "short_description" => "Music by the bay" },
      context: Event.translation_context, locales: ["ja"])
    expect(event.reload.translations).not_to have_key("title")
    expect(event.translations["short_description"]).to include(
      "_digest" => Translatable.digest("Music by the bay"), "ko" => "[ko] Music by the bay", "ja" => "[ja] Music by the bay")
    expect(event.translation_status).to eq("pending")

    described_class.perform_now("Event", event.id, %w[title])
    expect(event.reload.translations["title"]).to include("_digest" => Translatable.digest("New public title"),
      "ko" => "[ko] New public title", "ja" => "[ja] New public title")
    expect(event.translation_status).to eq("translated")
  end

  %w[pending failed unavailable untranslated translated withheld].each do |newer_status|
    it "saves untouched results while preserving a newer #{newer_status} status" do
      with_locales_enabled(%w[en ja], machine_translation: true)
      requested_at = event.reload.translation_requested_at
      digests = { "short_description" => Translatable.digest(event.short_description) }
      event.update_columns(translation_requested_at: requested_at + 1.second, translation_status: newer_status)

      described_class.perform_now("Event", event.id, %w[short_description], false, requested_at, digests)

      expect(event.reload.translation_status).to eq(newer_status)
      expect(event.translations["short_description"]["ja"]).to eq("[ja] Music by the bay")
    end
  end

  it "marks the record translated when an older full job completes remaining fields after a newer partial job settled" do
    with_locales_enabled(%w[en ja], machine_translation: true)
    older_requested_at = event.reload.translation_requested_at - 1.second
    older_digests = event.translatable_field_names.index_with { |field| Translatable.digest(event[field]) }

    event.update!(title: "Renamed Fiesta")
    described_class.perform_now("Event", event.id, %w[title])
    expect(event.reload.translation_status).to eq("untranslated")

    described_class.perform_now("Event", event.id, nil, false, older_requested_at, older_digests)

    expect(event.reload.translation_status).to eq("translated")
    expect(event.translations["title"]["ja"]).to eq("[ja] Renamed Fiesta")
    expect(event.translations["short_description"]["ja"]).to eq("[ja] Music by the bay")
  end

  it "keeps a newer pending status even when an older job completes remaining fields" do
    with_locales_enabled(%w[en ja], machine_translation: true)
    older_requested_at = event.reload.translation_requested_at
    older_digests = event.translatable_field_names.index_with { |field| Translatable.digest(event[field]) }

    event.update!(title: "Renamed Fiesta")
    event.update_columns(
      translations: { "title" => { "_digest" => Translatable.digest("Renamed Fiesta"), "ja" => "[ja] Renamed Fiesta" } },
      translation_status: "pending",
      translation_requested_at: older_requested_at + 1.second
    )

    described_class.perform_now("Event", event.id, nil, false, older_requested_at, older_digests)

    expect(event.reload.translation_complete?).to be(true)
    expect(event.translation_status).to eq("pending")
  end

  it "records a missing untouched result even when another field is superseded" do
    with_locales_enabled(%w[en ja], machine_translation: true)
    allow(service).to receive(:translate) do
      event.update_column(:title, "Renamed Fiesta")
      {}
    end

    described_class.perform_now("Event", event.id)

    expect(event.reload.translation_status).to eq("failed")
    expect(event.translations).not_to have_key("title")
  end

  it "preserves ownership and the source snapshot across retries" do
    with_locales_enabled(%w[en ja], machine_translation: true)
    requested_at = event.reload.translation_requested_at
    calls = 0
    allow(service).to receive(:translate) do
      calls += 1
      if calls == 1
        event.update_columns(title: "Renamed Fiesta", translation_requested_at: requested_at + 1.second,
          translation_status: "pending")
      end
      raise GtTranslationService::TranslationError, "HTTP 503"
    end

    perform_enqueued_jobs(only: described_class) { described_class.perform_later("Event", event.id, nil, false) }

    expect(service).to have_received(:translate).with({ "short_description" => "Music by the bay" },
      context: anything, locales: ["ja"]).exactly(3).times
    expect(event.reload.translation_status).to eq("pending")
  end

  it "does not settle a newer request when an older request reports unavailable" do
    with_locales_enabled(%w[en ja], machine_translation: true)
    requested_at = event.reload.translation_requested_at
    allow(service).to receive(:translate) do
      event.update_columns(translation_requested_at: requested_at + 1.second, translation_status: "failed")
      raise GtTranslationService::Unavailable, "HTTP 402"
    end

    described_class.perform_now("Event", event.id)

    expect(service).to have_received(:translate).once
    expect(event.reload.translation_status).to eq("failed")
  end

  it "clears its own pending status when dispatch is disabled during an unavailable request" do
    with_locales_enabled(%w[en ja], machine_translation: true)
    allow(service).to receive(:translate) do
      allow(GtTranslationService).to receive(:enabled?).and_return(false)
      raise GtTranslationService::Unavailable, "HTTP 402"
    end

    described_class.perform_now("Event", event.id)

    expect(service).to have_received(:translate).once
    expect(event.reload.translation_status).to eq("untranslated")
    expect(event.translations).to be_empty
  end

  it "requires actual target coverage for digest-only fields" do
    with_locales_enabled(%w[en], machine_translation: true)
    snapshot = event.translatable_field_names.index_with { |field| { "_digest" => Translatable.digest(event[field]) } }

    expect(event.machine_translation_current?("title", event.title, snapshot)).to be(false)
    expect(event.translation_complete?(snapshot)).to be(false)
  end

  it "stores only a digest and withholding marker and translates after a clean edit" do
    with_locales_enabled(%w[en ja], machine_translation: true)
    source = "Phone (671) 555-0100"
    event.update!(description: source)
    described_class.perform_now("Event", event.id)

    expect(service).to have_received(:translate).once.with(
      { "title" => event.title, "short_description" => event.short_description }, context: anything, locales: ["ja"])
    expect(event.reload.translations["description"]).to eq("_digest" => Translatable.digest(source), "_withheld" => true)
    expect(event.translation_status).to eq("withheld")
    expect(event.machine_translation_current?("description", locales: "ja")).to be(false)
    expect(event.translation_complete?).to be(false)
    expect(event.translated_value("description", "ja")).to eq([source, false])

    described_class.perform_now("Event", event.id, %w[description], true)
    expect(service).to have_received(:translate).once

    expect { event.update!(description: "Bring a chair") }.to have_enqueued_job(described_class)
    described_class.perform_now("Event", event.id, %w[description])
    expect(event.reload.translations["description"]).to eq(
      "_digest" => Translatable.digest("Bring a chair"), "ja" => "[ja] Bring a chair")
    expect(event.translation_status).to eq("translated")
  end

  it "stops when the event becomes hidden between ticket locale requests" do
    ticket = create(:ticket_type, event: event)
    allow(service).to receive(:translate) do |fields, locales:, **|
      event.update_columns(policy_hold_at: Time.current, policy_hold_scope: "hidden", policy_hold_reason: "Review")
      fake_translations(fields, locales)
    end
    described_class.perform_now("TicketType", ticket.id)
    expect(service).to have_received(:translate).once
    expect(ticket.reload.translation_status).to eq("untranslated")
    expect(ticket.translations).to be_empty
  end

  it "refuses queued jobs and new edits outside the event allowlist" do
    ticket = create(:ticket_type, event: event)
    allowed_event = create(:event, :published)
    stub_const("ENV", ENV.to_h.merge("HAFAPASS_MACHINE_TRANSLATION_EVENT_IDS" => allowed_event.id.to_s))

    expect { event.update!(title: "Public edit") }.not_to have_enqueued_job(described_class)
    expect { ticket.update!(name: "Public ticket edit") }.not_to have_enqueued_job(described_class)
    expect(Event.retranslate_with_ticket_types(event)).to eq(:not_public)
    [event, ticket].each do |record|
      expect(record.reload.translation_status).to eq("pending")
      described_class.perform_now(record.class.name, record.id)
      expect(record.reload.translation_status).to eq("untranslated")
    end
    expect(service).not_to have_received(:translate)
  end

  it "dispatches Japanese for an explicitly allowlisted rehearsal event and invalidates its cache" do
    with_locales_enabled(%w[en], machine_translation: true)
    event
    stub_const("ENV", ENV.to_h.merge("HAFAPASS_MACHINE_TRANSLATION_EVENT_IDS" => event.id.to_s,
      "HAFAPASS_LOCALE_PREVIEW_LOCALES" => "ja"))
    expect(PublicEventCache).to receive(:bump_after_commit!).and_wrap_original do |bump|
      expect(ApplicationRecord.with_connection(&:current_transaction)).to be_open
      bump.call
    end
    described_class.perform_now("Event", event.id)
    expect(service).to have_received(:translate).once.with(anything, context: Event.translation_context, locales: ["ja"])
    expect(event.reload.translations["title"]).to include("ja" => "[ja] Sunset Fiesta")
    expect(event.content_for("ja")).to include(locale: "en")
  end

  describe "wallet pass refresh after machine title writes" do
    let(:ticket_type) { create(:ticket_type, event: event, name: "General Admission") }

    def create_saved_wallet_pass(locale: "ja", provider: "apple")
      order = create(:order, event: event, locale: locale)
      item = create(:order_item, order: order, ticket_type: ticket_type)
      ticket = create(:ticket, order: order, event: event, ticket_type: ticket_type, order_item: item)
      WalletPass.create!(
        ticket: ticket,
        provider: provider,
        serial_number: "#{provider}-ticket-#{ticket.id}-v#{ticket.scan_credential_version}",
        scan_credential_version: ticket.scan_credential_version
      )
    end

    it "enqueues WalletPassFanoutJob with exact changed locales after commit when machine title completes or updates" do
      with_locales_enabled(%w[en ja ko], machine_translation: true)
      create_saved_wallet_pass(locale: "ja", provider: "apple")
      clear_enqueued_jobs

      observed_open_transactions = []
      allow(Wallet::PassSync).to receive(:event_changed).and_wrap_original do |original, *args, **kwargs|
        observed_open_transactions << ActiveRecord.all_open_transactions.size
        original.call(*args, **kwargs)
      end

      expect { described_class.perform_now("Event", event.id) }
        .to have_enqueued_job(WalletPassFanoutJob).with(event.id, locales: %w[ja ko]).exactly(:once)
      expect(observed_open_transactions).to eq([0])

      # Re-running with unchanged machine translations does not re-enqueue.
      expect { described_class.perform_now("Event", event.id) }.not_to have_enqueued_job(WalletPassFanoutJob)
      expect(observed_open_transactions).to eq([0])

      # Forced re-translation that only changes Japanese enqueues only ["ja"] after commit.
      allow(service).to receive(:translate) do |fields, locales:, **|
        locales == ["ja"] ? fake_translations(fields, locales, prefix: "forced ") : fake_translations(fields, locales)
      end
      expect { described_class.perform_now("Event", event.id, %w[title], true) }
        .to have_enqueued_job(WalletPassFanoutJob).with(event.id, locales: ["ja"]).exactly(:once)
      expect(observed_open_transactions).to eq([0, 0])
    end

    it "enqueues WalletPassFanoutJob for persisted partial locales when a later locale raises TranslationError" do
      with_locales_enabled(%w[en ja ko], machine_translation: true)
      create_saved_wallet_pass(locale: "ja", provider: "apple")
      clear_enqueued_jobs

      allow(service).to receive(:translate) do |fields, locales:, **|
        raise GtTranslationService::TranslationError, "HTTP 503" if locales == ["ko"]

        fake_translations(fields, locales)
      end

      expect do
        expect do
          described_class.new.perform("Event", event.id, nil, false, event.translation_requested_at, nil, %w[ja ko])
        end.to raise_error(GtTranslationService::TranslationError, "HTTP 503")
      end.to have_enqueued_job(WalletPassFanoutJob).with(event.id, locales: ["ja"]).exactly(:once)

      expect(event.reload.translations["title"]).to include("ja" => "[ja] Sunset Fiesta")
      expect(event.translations["title"]).not_to have_key("ko")
    end

    it "does not enqueue WalletPassFanoutJob when the surrounding transaction rolls back" do
      with_locales_enabled(%w[en ja], machine_translation: true)
      create_saved_wallet_pass(locale: "ja", provider: "apple")
      clear_enqueued_jobs

      expect do
        Event.transaction do
          described_class.perform_now("Event", event.id, %w[title])
          raise ActiveRecord::Rollback
        end
      end.not_to have_enqueued_job(WalletPassFanoutJob)

      expect(event.reload.translations).to be_empty
    end

    it "does not enqueue WalletPassFanoutJob when record.with_lock rolls back after registering the after-commit callback" do
      with_locales_enabled(%w[en ja], machine_translation: true)
      create_saved_wallet_pass(locale: "ja", provider: "apple")
      clear_enqueued_jobs

      wallet_callback_registered = false
      allow(ActiveRecord).to receive(:after_all_transactions_commit).and_wrap_original do |original, &block|
        original.call(&block)
        if block.source_location&.first&.end_with?("translate_record_job.rb")
          wallet_callback_registered = true
          raise ActiveRecord::Rollback
        end
      end

      expect { described_class.perform_now("Event", event.id, %w[title]) }
        .not_to have_enqueued_job(WalletPassFanoutJob)

      expect(wallet_callback_registered).to be(true)
      expect(event.reload.translations).to be_empty
    end

    it "skips WalletPassFanoutJob for description-only writes, manual-override-shadowed locales, preview-only locales, and TicketType writes" do
      with_locales_enabled(%w[en ja], machine_translation: true)
      create_saved_wallet_pass(locale: "ja", provider: "apple")
      event.update!(description: "Bring a chair")
      clear_enqueued_jobs

      # Description-only translation never changes wallet titles.
      expect { described_class.perform_now("Event", event.id, %w[description]) }
        .not_to have_enqueued_job(WalletPassFanoutJob)
      expect(event.reload.translations.dig("description", "ja")).to eq("[ja] Bring a chair")

      # TicketType names on wallet passes stay organizer English, so TicketType translations never fan out.
      expect { described_class.perform_now("TicketType", ticket_type.id) }
        .not_to have_enqueued_job(WalletPassFanoutJob)
      expect(ticket_type.reload.translations.dig("name", "ja")).to eq("[ja] General Admission")

      # Manual organizer override shadows machine translation for Japanese.
      event.update!(supported_locales: %w[en ja], localized_content: { "ja" => { "title" => "[JA_ORGANIZER_TITLE]" } })
      clear_enqueued_jobs
      expect { described_class.perform_now("Event", event.id, %w[title]) }
        .not_to have_enqueued_job(WalletPassFanoutJob)

      # When Korean is also enabled without a manual override, only Korean triggers wallet refresh.
      with_locales_enabled(%w[en ja ko], machine_translation: true)
      create_saved_wallet_pass(locale: "ko", provider: "apple")
      clear_enqueued_jobs
      expect { described_class.perform_now("Event", event.id, %w[title]) }
        .to have_enqueued_job(WalletPassFanoutJob).with(event.id, locales: ["ko"]).exactly(:once)

      # Preview-only allowlisted rehearsal writes never trigger buyer wallet fan-out while HAFAPASS_ENABLED_LOCALES is en.
      event.update_columns(translations: {}, supported_locales: ["en"], localized_content: {})
      with_locales_enabled(%w[en], machine_translation: true)
      stub_const("ENV", ENV.to_h.merge(
        "HAFAPASS_MACHINE_TRANSLATION_EVENT_IDS" => event.id.to_s,
        "HAFAPASS_LOCALE_PREVIEW_LOCALES" => "ja"
      ))
      clear_enqueued_jobs
      expect { described_class.perform_now("Event", event.id, %w[title]) }
        .not_to have_enqueued_job(WalletPassFanoutJob)
      expect(event.reload.translations.dig("title", "ja")).to eq("[ja] Sunset Fiesta")
    end
  end

  it "restricts outbound GT requests to the bounded locales argument and preserves existing translations" do
    with_locales_enabled(%w[en ja ko], machine_translation: true)
    event.update!(supported_locales: %w[en ja], localized_content: { "ja" => { "title" => "Reviewed JA Title" } })
    event.update_columns(
      translations: {
        "title" => { "_digest" => Translatable.digest(event.title), "ja" => "Curated JA Title" },
        "short_description" => { "_digest" => Translatable.digest(event.short_description), "ja" => "Curated JA Short" }
      },
      translation_status: "translated"
    )

    described_class.perform_now("Event", event.id, nil, false, event.translation_requested_at, nil, ["ko"])

    expect(service).to have_received(:translate).once.with(
      { "title" => "Sunset Fiesta", "short_description" => "Music by the bay" },
      context: Event.translation_context,
      locales: ["ko"]
    )
    expect(service).not_to have_received(:translate).with(anything, context: anything, locales: ["ja"])
    expect(event.reload.translations["title"]).to include("ja" => "Curated JA Title", "ko" => "[ko] Sunset Fiesta")
    expect(event.localized_content).to eq("ja" => { "title" => "Reviewed JA Title" })
    expect(event.translation_status).to eq("translated")
  end

  it "settles a bounded single-locale job as untranslated (not failed or translated) when another enabled locale is still missing" do
    with_locales_enabled(%w[en ja ko], machine_translation: true)

    described_class.perform_now("Event", event.id, nil, false, event.translation_requested_at, nil, ["ja"])

    expect(service).to have_received(:translate).once.with(anything, context: Event.translation_context, locales: ["ja"])
    expect(service).not_to have_received(:translate).with(anything, context: anything, locales: ["ko"])
    expect(event.reload.translations["title"].keys).to contain_exactly("_digest", "ja")
    expect(event.translation_complete?(locales: ["ja"])).to be(true)
    expect(event.translation_complete?).to be(false)
    expect(event.translation_status).to eq("untranslated")
  end

  it "preserves bounded locales across retries and skips disallowed requested locales" do
    with_locales_enabled(%w[en ja ko], machine_translation: true)
    event
    calls = 0
    allow(service).to receive(:translate) do |fields, locales:, **|
      calls += 1
      raise GtTranslationService::TranslationError, "HTTP 503" if calls == 1

      fake_translations(fields, locales)
    end

    perform_enqueued_jobs(only: described_class) do
      described_class.perform_later("Event", event.id, nil, false, nil, nil, ["ja"])
    end

    expect(service).to have_received(:translate).twice.with(anything, context: Event.translation_context, locales: ["ja"])
    expect(service).not_to have_received(:translate).with(anything, context: anything, locales: ["ko"])
    expect(event.reload.translations["title"].keys).to contain_exactly("_digest", "ja")

    with_locales_enabled(%w[en ja], machine_translation: true)
    described_class.perform_now("Event", event.id, nil, false, event.translation_requested_at, nil, ["ko"])
    expect(service).not_to have_received(:translate).with(anything, context: anything, locales: ["ko"])
  end

  it "persists already-paid locale results before re-raising TranslationError and skips them on retry" do
    with_locales_enabled(%w[en ja ko], machine_translation: true)
    event
    ko_calls = 0
    allow(service).to receive(:translate) do |fields, locales:, **|
      if locales == ["ko"]
        ko_calls += 1
        raise GtTranslationService::TranslationError, "HTTP 503" if ko_calls == 1
      end

      fake_translations(fields, locales)
    end

    # Direct perform call simulates backfill/worker catching TranslationError:
    expect {
      described_class.new.perform("Event", event.id, nil, false, event.translation_requested_at, nil, %w[ja ko])
    }.to raise_error(GtTranslationService::TranslationError, "HTTP 503")

    event.reload
    expect(event.translations["title"]).to include("ja" => "[ja] Sunset Fiesta")
    expect(event.translations["title"]).not_to have_key("ko")
    expect(event.translations["short_description"]).to include("ja" => "[ja] Music by the bay")
    expect(event.translation_status).to eq("pending")

    # Retry only requests ko because ja is already persisted and current:
    described_class.perform_now("Event", event.id, nil, false, event.translation_requested_at, nil, %w[ja ko])

    expect(service).to have_received(:translate).once.with(anything, context: Event.translation_context, locales: ["ja"])
    expect(service).to have_received(:translate).twice.with(anything, context: Event.translation_context, locales: ["ko"])
    expect(event.reload.translation_status).to eq("translated")
    expect(event.translations["title"]).to include("ja" => "[ja] Sunset Fiesta", "ko" => "[ko] Sunset Fiesta")
  end

  it "persists already-paid locale results and settles as failed when retries exhaust on a later locale" do
    with_locales_enabled(%w[en ja ko], machine_translation: true)
    event
    allow(service).to receive(:translate) do |fields, locales:, **|
      raise GtTranslationService::TranslationError, "HTTP 503" if locales == ["ko"]

      fake_translations(fields, locales)
    end

    perform_enqueued_jobs(only: described_class) do
      described_class.perform_later("Event", event.id, nil, false, event.translation_requested_at, nil, %w[ja ko])
    end

    expect(service).to have_received(:translate).once.with(anything, context: Event.translation_context, locales: ["ja"])
    expect(service).to have_received(:translate).exactly(4).times.with(anything, context: Event.translation_context, locales: ["ko"])
    expect(event.reload.translations["title"]).to include("ja" => "[ja] Sunset Fiesta")
    expect(event.translations["title"]).not_to have_key("ko")
    expect(event.translation_status).to eq("failed")
  end

  it "persists already-paid locale results and settles as unavailable when a later locale raises Unavailable" do
    with_locales_enabled(%w[en ja ko], machine_translation: true)
    event
    allow(service).to receive(:translate) do |fields, locales:, **|
      raise GtTranslationService::Unavailable, "HTTP 402" if locales == ["ko"]

      fake_translations(fields, locales)
    end

    perform_enqueued_jobs(only: described_class) do
      described_class.perform_later("Event", event.id, nil, false, event.translation_requested_at, nil, %w[ja ko])
    end

    expect(service).to have_received(:translate).once.with(anything, context: Event.translation_context, locales: ["ja"])
    expect(service).to have_received(:translate).once.with(anything, context: Event.translation_context, locales: ["ko"])
    expect(event.reload.translations["title"]).to include("ja" => "[ja] Sunset Fiesta")
    expect(event.translations["title"]).not_to have_key("ko")
    expect(event.translation_status).to eq("unavailable")
  end
end

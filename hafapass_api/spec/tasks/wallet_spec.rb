# frozen_string_literal: true

require "rails_helper"
require "rake"

RSpec.describe "wallet:refresh_passes" do
  include ActiveJob::TestHelper

  before do
    Rails.application.load_tasks unless Rake::Task.task_defined?("wallet:refresh_passes")
    clear_enqueued_jobs
  end

  def create_saved_pass(event:, locale: "en", provider: "apple")
    ticket_type = event.ticket_types.first || create(:ticket_type, event: event, name: "General Admission")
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

  def run_task(env_overrides = {})
    base_env = ENV.to_h.except("DRY_RUN", "EVENT_IDS", "LOCALES")
    stub_const("ENV", base_env.merge(env_overrides))
    Rake::Task["wallet:refresh_passes"].execute
  end

  it "previews matching events with zero enqueues and zero writes when DRY_RUN=true" do
    event_with_pass = create(:event, :published)
    _event_without_pass = create(:event, :published)
    wallet_pass = create_saved_pass(event: event_with_pass, locale: "ja", provider: "apple")
    clear_enqueued_jobs

    expect do
      expect { run_task("DRY_RUN" => "true") }
        .to output(/DRY RUN \(no jobs enqueued\).*matched_events=1 matched_passes=1 enqueued_events=0/m).to_stdout
    end.not_to have_enqueued_job(WalletPassFanoutJob)

    expect(wallet_pass.reload.content_digest).to be_nil
    expect(wallet_pass.synced_at).to be_nil
  end

  it "fans out WalletPassFanoutJob for every event with saved passes and skips events without passes" do
    first_event = create(:event, :published)
    second_event = create(:event, :published)
    _no_pass_event = create(:event, :published)
    create_saved_pass(event: first_event, locale: "en", provider: "apple")
    create_saved_pass(event: second_event, locale: "ja", provider: "google")
    clear_enqueued_jobs

    expect do
      expect { run_task }
        .to output(/ENQUEUED event_ids=all locales=all.*matched_events=2 matched_passes=2 enqueued_events=2/m).to_stdout
    end.to have_enqueued_job(WalletPassFanoutJob).with(first_event.id).exactly(:once)
      .and have_enqueued_job(WalletPassFanoutJob).with(second_event.id).exactly(:once)
  end

  it "accepts explicit DRY_RUN=false and scopes by EVENT_IDS" do
    first_event = create(:event, :published)
    second_event = create(:event, :published)
    no_pass_event = create(:event, :published)
    create_saved_pass(event: first_event, locale: "ja", provider: "apple")
    create_saved_pass(event: second_event, locale: "ja", provider: "apple")
    clear_enqueued_jobs

    expect do
      expect { run_task("DRY_RUN" => "false", "EVENT_IDS" => "#{first_event.id}, #{no_pass_event.id}") }
        .to output(/ENQUEUED event_ids=#{[first_event.id, no_pass_event.id].sort.join(",")}.*matched_events=1 matched_passes=1 enqueued_events=1/m)
        .to_stdout
    end.to have_enqueued_job(WalletPassFanoutJob).with(first_event.id).exactly(:once)

    enqueued_event_ids = enqueued_jobs
      .select { |job| job["job_class"] == "WalletPassFanoutJob" }
      .map { |job| job["arguments"].first }
    expect(enqueued_event_ids).to eq([first_event.id])
  end

  it "scopes by LOCALES across Japanese Apple passes and Google passes while skipping English-only Apple events" do
    ja_apple_event = create(:event, :published)
    en_apple_event = create(:event, :published)
    en_google_event = create(:event, :published)
    create_saved_pass(event: ja_apple_event, locale: "ja", provider: "apple")
    create_saved_pass(event: en_apple_event, locale: "en", provider: "apple")
    create_saved_pass(event: en_google_event, locale: "en", provider: "google")
    clear_enqueued_jobs

    expect do
      expect { run_task("LOCALES" => "ja") }
        .to output(/ENQUEUED event_ids=all locales=ja.*matched_events=2 matched_passes=2 enqueued_events=2/m)
        .to_stdout
    end.to have_enqueued_job(WalletPassFanoutJob).with(ja_apple_event.id, locales: ["ja"]).exactly(:once)
      .and have_enqueued_job(WalletPassFanoutJob).with(en_google_event.id, locales: ["ja"]).exactly(:once)

    enqueued_event_ids = enqueued_jobs
      .select { |job| job["job_class"] == "WalletPassFanoutJob" }
      .map { |job| job["arguments"].first }
    expect(enqueued_event_ids).to contain_exactly(ja_apple_event.id, en_google_event.id)
  end

  describe "invalid input rejection" do
    let!(:event) { create(:event, :published) }

    before do
      create_saved_pass(event: event, locale: "ja", provider: "apple")
      clear_enqueued_jobs
    end

    ["", "   ", "1", "0", "yes", "invalid"].each do |bad_dry_run|
      it "rejects DRY_RUN=#{bad_dry_run.inspect} without enqueuing jobs" do
        expect { run_task("DRY_RUN" => bad_dry_run) }
          .to raise_error(SystemExit)
          .and output(/DRY_RUN must be "true" or "false"/).to_stderr
        expect(enqueued_jobs).to be_empty
      end
    end

    ["", "   ", "0", "-1", "abc", "1,", ",1", "1,,2", "01", "1.5"].each do |bad_event_ids|
      it "rejects EVENT_IDS=#{bad_event_ids.inspect} without enqueuing jobs" do
        expect { run_task("EVENT_IDS" => bad_event_ids) }
          .to raise_error(SystemExit)
          .and output(/EVENT_IDS must be a comma-separated list of positive integers/).to_stderr
        expect(enqueued_jobs).to be_empty
      end
    end

    ["", "   ", "en", "ja,en", "fr", "ja,", ",ja"].each do |bad_locales|
      it "rejects LOCALES=#{bad_locales.inspect} without enqueuing jobs" do
        expect { run_task("LOCALES" => bad_locales) }
          .to raise_error(SystemExit)
          .and output(/LOCALES must be comma-separated supported non-English locales/).to_stderr
        expect(enqueued_jobs).to be_empty
      end
    end
  end
end

# frozen_string_literal: true

require "spec_helper"
require "digest"
require "fileutils"
require "json"
require "open3"
require "tmpdir"
require_relative "../../app/services/translation_catalog_parity"

RSpec.describe TranslationCatalogParity do
  let(:api_root) { File.expand_path("../..", __dir__) }

  def write_manifest_for_locales(dir, locales)
    en_email_sha = Digest::SHA256.file(File.join(dir, "config/email_locales/en.yml")).hexdigest
    en_doc_sha = Digest::SHA256.file(File.join(dir, "config/locales/ticket_documents.en.yml")).hexdigest
    entries = {}
    Array(locales).each do |locale|
      email_path = File.join(dir, "config/email_locales/#{locale}.yml")
      doc_path = File.join(dir, "config/locales/ticket_documents.#{locale}.yml")
      entries[locale] = {
        "sources" => {
          "email_en_yml" => en_email_sha,
          "documents_en_yml" => en_doc_sha
        },
        "targets" => {
          "email_yml" => File.exist?(email_path) ? Digest::SHA256.file(email_path).hexdigest : nil,
          "documents_yml" => File.exist?(doc_path) ? Digest::SHA256.file(doc_path).hexdigest : nil
        }
      }
    end
    File.write(
      File.join(dir, "config/translation_catalog_manifest.json"),
      "#{JSON.pretty_generate({ 'version' => 1, 'locales' => entries })}\n"
    )
  end

  def write_fixture_repo(dir, overrides: {}, manifest_locales: nil)
    FileUtils.mkdir_p(File.join(dir, "config/email_locales"))
    FileUtils.mkdir_p(File.join(dir, "config/locales"))

    en_email = <<~YAML
      emails:
        greeting: "Hello %{name}"
        footer: "Thank you"
    YAML
    en_doc = <<~YAML
      en:
        ticket_documents:
          pdf:
            seller_line: "Sold by %{seller}"
          wallet:
            status_change: "Ticket status: %@"
    YAML

    File.write(File.join(dir, "config/email_locales/en.yml"), overrides.fetch(:en_email, en_email))
    File.write(File.join(dir, "config/locales/ticket_documents.en.yml"), overrides.fetch(:en_doc, en_doc))

    locales_with_docs = []
    TranslationCatalogParity::TARGET_LOCALES.each do |locale|
      email_content = overrides.fetch(:"email_#{locale}", <<~YAML)
        emails:
          greeting: "[#{locale}] %{name}"
          footer: "[#{locale}] ok"
      YAML
      File.write(File.join(dir, "config/email_locales/#{locale}.yml"), email_content) unless email_content.nil?

      next unless overrides.key?(:"doc_#{locale}")

      doc_content = overrides[:"doc_#{locale}"]
      next if doc_content.nil?

      File.write(File.join(dir, "config/locales/ticket_documents.#{locale}.yml"), doc_content)
      locales_with_docs << locale
    end

    if overrides.key?(:manifest)
      File.write(File.join(dir, "config/translation_catalog_manifest.json"), overrides[:manifest]) unless overrides[:manifest].nil?
    else
      write_manifest_for_locales(dir, manifest_locales.nil? ? locales_with_docs : manifest_locales)
    end
  end

  it "passes offline against the committed repository during bootstrap when no target locale is enabled" do
    result = described_class.verify(api_root: api_root, env: { "HAFAPASS_ENABLED_LOCALES" => "en" })

    expect(result[:ok]).to be(true), result[:problems].join("\n")
    expect(result[:release_locales]).to eq([])
  end

  it "resolves enabled release locales from HAFAPASS_ENABLED_LOCALES, rollout env, and explicit overrides" do
    locales = described_class.effective_release_locales(
      env: {
        "HAFAPASS_ENABLED_LOCALES" => "en, ja, fil",
        "HAFAPASS_PARITY_ROLLOUT_LOCALES" => "pt, ja"
      },
      base_locales: %w[ko]
    )

    expect(locales).to eq(%w[ko pt ja tl])
  end

  it "passes strict verification when an enabled release locale has valid email and ticket document YAML" do
    Dir.mktmpdir("hafapass-rails-parity-ok") do |dir|
      write_fixture_repo(dir, overrides: {
        doc_ja: <<~YAML
          ja:
            ticket_documents:
              pdf:
                seller_line: "販売者: %{seller}"
              wallet:
                status_change: "チケット状況: %@"
        YAML
      })

      result = described_class.verify(api_root: dir, env: { "HAFAPASS_ENABLED_LOCALES" => "en,ja" })
      expect(result[:ok]).to be(true), result[:problems].join("\n")
      expect(result[:release_locales]).to eq(["ja"])
    end
  end

  it "fails strict verification when an enabled release locale is missing ticket_documents.<locale>.yml" do
    Dir.mktmpdir("hafapass-rails-parity-missing-doc") do |dir|
      write_fixture_repo(dir)

      result = described_class.verify(api_root: dir, env: { "HAFAPASS_ENABLED_LOCALES" => "en,tl" })
      expect(result[:ok]).to be(false)
      expect(result[:problems]).to include(match(/ticket_documents\.tl\.yml: missing required release locale document catalog/))
    end
  end

  it "fails strict verification on missing keys, placeholder drift, or unsafe markup in enabled locales" do
    Dir.mktmpdir("hafapass-rails-parity-broken") do |dir|
      write_fixture_repo(dir, overrides: {
        email_ja: <<~YAML,
          emails:
            greeting: "こんにちは %{wrong}"
        YAML
        doc_ja: <<~YAML
          ja:
            ticket_documents:
              pdf:
                seller_line: "<script>alert(1)</script> %{seller}"
              wallet:
                status_change: "チケット状況"
        YAML
      })

      result = described_class.verify(api_root: dir, env: { "HAFAPASS_ENABLED_LOCALES" => "en,ja" })
      expect(result[:ok]).to be(false)
      expect(result[:problems]).to include(
        match(/email_locales\/ja\.yml: missing key emails\.footer/),
        match(/email_locales\/ja\.yml: emails\.greeting placeholder mismatch/),
        match(/ticket_documents\.ja\.yml: ticket_documents\.pdf\.seller_line contains disallowed markup tag/),
        match(/ticket_documents\.ja\.yml: ticket_documents\.wallet\.status_change placeholder mismatch/)
      )
    end
  end

  it "reports a clean parity error instead of raising when YAML contains aliases" do
    Dir.mktmpdir("hafapass-rails-parity-alias") do |dir|
      write_fixture_repo(dir, overrides: {
        email_ja: <<~YAML,
          emails:
            greeting: &g "こんにちは %{name}"
            footer: *g
        YAML
        doc_ja: <<~YAML
          ja:
            ticket_documents:
              pdf:
                seller_line: &s "販売者: %{seller}"
              wallet:
                status_change: *s
        YAML
      })

      result = described_class.verify(api_root: dir, env: { "HAFAPASS_ENABLED_LOCALES" => "en,ja" })
      expect(result[:ok]).to be(false)
      expect(result[:problems]).to include(
        match(/email_locales\/ja\.yml: not valid YAML/),
        match(/ticket_documents\.ja\.yml: not valid YAML/)
      )
    end
  end

  it "blocks bin/release-migrate before running db:migrate when an enabled release locale fails catalog parity" do
    Dir.mktmpdir("hafapass-release-migrate-parity") do |stub_dir|
      File.write(File.join(stub_dir, "bundle"), <<~RUBY)
        #!#{RbConfig.ruby}
        puts "SHOULD_NOT_RUN_MIGRATE"
      RUBY
      File.chmod(0o755, File.join(stub_dir, "bundle"))

      env = {
        "PATH" => "#{stub_dir}:#{ENV.fetch('PATH')}",
        "RAILS_ENV" => "staging",
        "HAFAPASS_ENABLED_LOCALES" => "en,tl",
        "DATABASE_URL" => "postgresql://ep-fixture-pooler.example.neon.tech/hafapass_staging",
        "STAGING_DATABASE_URL" => "postgresql://ep-fixture-pooler.example.neon.tech/hafapass_staging",
        "DATABASE_MIGRATION_URL" => "postgresql://ep-fixture.example.neon.tech/hafapass_staging"
      }

      output, error, status = Open3.capture3(env, File.join(api_root, "bin/release-migrate"), chdir: api_root)
      expect(status.exitstatus).to eq(1)
      expect(output).to be_empty
      expect(error).to include("Rails translation catalog parity failed")
      expect(error).to include("ticket_documents.tl.yml")
    end
  end

  it "passes English-only bootstrap with empty locales manifest, and fails enabled locales on stale English wording or unapproved target edits" do
    Dir.mktmpdir("hafapass-rails-parity-manifest") do |dir|
      ja_doc = <<~YAML
        ja:
          ticket_documents:
            pdf:
              seller_line: "販売者: %{seller}"
            wallet:
              status_change: "チケット状況: %@"
      YAML
      write_fixture_repo(dir, overrides: { doc_ja: ja_doc }, manifest_locales: [])

      # (a) English-only bootstrap passes with {"version": 1, "locales": {}}
      bootstrap = described_class.verify(api_root: dir, env: { "HAFAPASS_ENABLED_LOCALES" => "en" })
      expect(bootstrap[:ok]).to be(true), bootstrap[:problems].join("\n")

      # Missing manifest entry fails when ja is enabled
      missing_entry = described_class.verify(api_root: dir, env: { "HAFAPASS_ENABLED_LOCALES" => "en,ja" })
      expect(missing_entry[:ok]).to be(false)
      expect(missing_entry[:problems]).to include(match(/missing approval manifest entry for enabled locale 'ja'/))

      # (b) Matching manifest hashes pass when ja is enabled
      write_manifest_for_locales(dir, ["ja"])
      approved = described_class.verify(api_root: dir, env: { "HAFAPASS_ENABLED_LOCALES" => "en,ja" })
      expect(approved[:ok]).to be(true), approved[:problems].join("\n")

      # (c) Changing English wording with identical placeholders fails Rails parity as stale
      updated_en_doc = <<~YAML
        en:
          ticket_documents:
            pdf:
              seller_line: "Sold by %{seller}"
            wallet:
              status_change: "Ticket revoked: %@"
      YAML
      File.write(File.join(dir, "config/locales/ticket_documents.en.yml"), updated_en_doc)
      stale_source = described_class.verify(api_root: dir, env: { "HAFAPASS_ENABLED_LOCALES" => "en,ja" })
      expect(stale_source[:ok]).to be(false)
      expect(stale_source[:problems]).to include(match(/locale 'ja' is stale.*documents_en_yml/))

      # Restore English doc, then (d) modify target catalog without updating manifest -> fails
      write_fixture_repo(dir, overrides: { doc_ja: ja_doc }, manifest_locales: ["ja"])
      File.write(File.join(dir, "config/email_locales/ja.yml"), "emails:\n  greeting: \"更新済み %{name}\"\n  footer: \"ありがとう\"\n")
      unapproved_target = described_class.verify(api_root: dir, env: { "HAFAPASS_ENABLED_LOCALES" => "en,ja" })
      expect(unapproved_target[:ok]).to be(false)
      expect(unapproved_target[:problems]).to include(match(/locale 'ja' target 'email_yml' was modified without updating the approval manifest/))
    end
  end
end

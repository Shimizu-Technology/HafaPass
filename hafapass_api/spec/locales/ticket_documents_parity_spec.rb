# frozen_string_literal: true

require "spec_helper"
require "pathname"
require "yaml"

# Independent parsed YAML parity validation for Rails locale catalogs:
# - config/locales/ticket_documents.<locale>.yml (top-level <locale>: root key,
#   excluded from gt.config.json which covers only frontend JSON and rootless email YAML)
# - config/email_locales/<locale>.yml (rootless YAML with top-level emails: key)
#
# Bootstrap transition: RELEASE_GATE_LOCALES starts empty ([]) while Japanese is
# disabled during T5a-T7c so English-only source additions are not rejected before
# T8's Japanese generation pass. Once T8 promotes "ja" into RELEASE_GATE_LOCALES,
# every ja-enabled source change requires validated catalogs in the same commit.
module TicketDocumentsParity
  RELEASE_GATE_LOCALES = [].freeze
  DOCUMENT_PLACEHOLDER = /%\{\w+\}|%@/
  EMAIL_PLACEHOLDER = /%\{\w+\}/
  UNSAFE_TAG = /<\s*(?:script|iframe|object|embed|style|svg|math)\b/i
  UNSAFE_EVENT_ATTR = /\son[a-z]+\s*=/i
  UNSAFE_SCHEME = /(?:javascript|data|vbscript)\s*:/i
  TAG_PATTERN = %r{<(/?)((?:[A-Za-z][A-Za-z0-9:_-]*|\d+))(\s[^<>]*?)?(/?)>}
  VOID_HTML_TAGS = %w[area base br col embed hr img input link meta param source track wbr].freeze

  module_function

  def effective_release_locales(env = ENV)
    rollout = env.fetch("HAFAPASS_PARITY_ROLLOUT_LOCALES", "")
      .split(",")
      .map(&:strip)
      .reject(&:empty?)
    (RELEASE_GATE_LOCALES + rollout).uniq
  end

  def validate_document_yaml(english_yaml, translated_yaml, locale:, file:, strict_keys: true)
    en_parsed = safe_parse_yaml(english_yaml, "ticket_documents.en.yml")
    return [en_parsed[:error]] if en_parsed[:error]

    en_body, en_err = unwrap_locale_root(en_parsed[:data], "en", "ticket_documents.en.yml")
    return [en_err] if en_err

    tr_parsed = safe_parse_yaml(translated_yaml, file)
    return [tr_parsed[:error]] if tr_parsed[:error]

    tr_body, tr_err = unwrap_locale_root(tr_parsed[:data], locale, file)
    return [tr_err] if tr_err

    compare_nodes(
      en_body,
      tr_body,
      file: file,
      strict_keys: strict_keys,
      placeholder_pattern: DOCUMENT_PLACEHOLDER
    )
  end

  def validate_email_yaml(english_yaml, translated_yaml, file:, strict_keys: true)
    en_parsed = safe_parse_yaml(english_yaml, "config/email_locales/en.yml")
    return [en_parsed[:error]] if en_parsed[:error]

    tr_parsed = safe_parse_yaml(translated_yaml, file)
    return [tr_parsed[:error]] if tr_parsed[:error]

    compare_nodes(
      en_parsed[:data],
      tr_parsed[:data],
      file: file,
      strict_keys: strict_keys,
      placeholder_pattern: EMAIL_PLACEHOLDER
    )
  end

  def safe_parse_yaml(source, file)
    duplicate = find_duplicate_yaml_key(Psych.parse(source))
    return { error: "#{file}: not valid YAML (duplicate key '#{duplicate}')" } if duplicate

    parsed = YAML.safe_load(source, aliases: false)
    return { error: "#{file}: root must be a YAML mapping" } unless parsed.is_a?(Hash)

    { data: parsed }
  rescue Psych::SyntaxError, Psych::DisallowedClass => e
    { error: "#{file}: not valid YAML (#{e.message.lines.first&.strip})" }
  end

  def find_duplicate_yaml_key(node)
    return nil unless node

    case node
    when Psych::Nodes::Document
      find_duplicate_yaml_key(node.root)
    when Psych::Nodes::Mapping
      seen = {}
      node.children.each_slice(2) do |key_node, value_node|
        if key_node.is_a?(Psych::Nodes::Scalar)
          return key_node.value if seen.key?(key_node.value)

          seen[key_node.value] = true
        end
        nested = find_duplicate_yaml_key(value_node)
        return nested if nested
      end
      nil
    when Psych::Nodes::Sequence
      node.children.each do |child|
        nested = find_duplicate_yaml_key(child)
        return nested if nested
      end
      nil
    end
  end

  def unwrap_locale_root(parsed, locale, file)
    unless parsed.keys == [locale]
      return [nil, "#{file}: expected single top-level locale root '#{locale}', got #{parsed.keys.inspect}"]
    end

    body = parsed[locale]
    return [nil, "#{file}: locale root '#{locale}' must be a YAML mapping"] unless body.is_a?(Hash)

    [body, nil]
  end

  def compare_nodes(english, translated, file:, strict_keys:, placeholder_pattern:, path: nil)
    problems = []
    label = path || "<root>"

    if node_kind(english) != node_kind(translated)
      return ["#{file}: #{label} type mismatch (expected #{node_kind(english)}, got #{node_kind(translated)})"]
    end

    case english
    when Hash
      if strict_keys
        (english.keys - translated.keys).each do |missing_key|
          problems << "#{file}: missing key #{join_path(path, missing_key)}"
        end
        (translated.keys - english.keys).each do |extra_key|
          problems << "#{file}: extra key #{join_path(path, extra_key)}"
        end
      end

      english.each do |key, en_child|
        next unless translated.key?(key)

        problems.concat(
          compare_nodes(
            en_child,
            translated[key],
            file: file,
            strict_keys: strict_keys,
            placeholder_pattern: placeholder_pattern,
            path: join_path(path, key)
          )
        )
      end
    when Array
      if english.length != translated.length
        problems << "#{file}: #{label} array length mismatch (expected #{english.length}, got #{translated.length})"
      end
      [english.length, translated.length].min.times do |index|
        problems.concat(
          compare_nodes(
            english[index],
            translated[index],
            file: file,
            strict_keys: strict_keys,
            placeholder_pattern: placeholder_pattern,
            path: "#{label}[#{index}]"
          )
        )
      end
    when String
      problems.concat(validate_string(english, translated, file: file, label: label, placeholder_pattern: placeholder_pattern))
    end

    problems
  end

  def validate_string(english, translated, file:, label:, placeholder_pattern:)
    problems = []

    if !english.strip.empty? && translated.strip.empty?
      return ["#{file}: #{label} must not be blank"]
    end
    if english.empty? && !translated.empty?
      return ["#{file}: #{label} must stay empty to match English"]
    end

    en_placeholders = english.scan(placeholder_pattern).sort
    tr_placeholders = translated.scan(placeholder_pattern).sort
    if en_placeholders != tr_placeholders
      problems << "#{file}: #{label} placeholder mismatch (expected #{en_placeholders.inspect}, got #{tr_placeholders.inspect})"
    end

    if translated.gsub(/%\{\w+\}/, "").include?("%{")
      problems << "#{file}: #{label} has malformed %{placeholder} syntax"
    end

    problems.concat(validate_safe_markup(english, translated, file: file, label: label))
    problems
  end

  def validate_safe_markup(english, translated, file:, label:)
    problems = []
    problems << "#{file}: #{label} contains disallowed markup tag" if UNSAFE_TAG.match?(translated)
    problems << "#{file}: #{label} contains disallowed URL scheme" if UNSAFE_SCHEME.match?(translated) && !UNSAFE_SCHEME.match?(english)

    en_tags, = extract_tags(english)
    tr_tags, tr_tag_errors = extract_tags(translated)
    tr_tag_errors.each { |err| problems << "#{file}: #{label} #{err}" }
    if en_tags != tr_tags
      problems << "#{file}: #{label} changed markup tags (expected #{en_tags.inspect}, got #{tr_tags.inspect})"
    end

    problems
  end

  def extract_tags(text)
    tags = []
    stack = []
    errors = []

    text.scan(TAG_PATTERN) do |closing, name, attrs, self_closing|
      errors << "contains disallowed inline event handler on <#{name}>" if attrs && UNSAFE_EVENT_ATTR.match?(attrs)
      is_closing = closing == "/"
      is_self_closing = self_closing == "/" || (!is_closing && VOID_HTML_TAGS.include?(name.downcase))

      if is_closing && self_closing == "/"
        errors << "contains malformed closing tag </#{name}/>"
      elsif is_self_closing
        tags << "#{name}/"
      elsif is_closing
        if stack.empty? || stack.last != name
          errors << "contains unbalanced closing tag </#{name}>"
        else
          stack.pop
        end
      else
        tags << name
        stack << name
      end
    end

    errors << "has unclosed markup tag <#{stack.last}>" unless stack.empty?
    [tags.sort, errors]
  end

  def node_kind(value)
    case value
    when Hash then "mapping"
    when Array then "array"
    when String then "string"
    when Integer, Float then "number"
    when TrueClass, FalseClass then "boolean"
    when NilClass then "null"
    else value.class.name
    end
  end

  def join_path(prefix, key)
    prefix ? "#{prefix}.#{key}" : key.to_s
  end
end

RSpec.describe "Ticket documents and Rails email locale parity" do
  let(:api_root) { Pathname.new(__dir__).join("../..").expand_path }
  let(:locales_dir) { api_root.join("config/locales") }
  let(:email_locales_dir) { api_root.join("config/email_locales") }
  let(:english_doc_yaml) { File.read(locales_dir.join("ticket_documents.en.yml")) }
  let(:english_email_yaml) { File.read(email_locales_dir.join("en.yml")) }

  it "starts with an empty release-gate locale list during bootstrap" do
    expect(TicketDocumentsParity::RELEASE_GATE_LOCALES).to eq([])
  end

  it "parses ticket_documents.en.yml cleanly under the en locale root" do
    parsed = TicketDocumentsParity.safe_parse_yaml(english_doc_yaml, "ticket_documents.en.yml")
    expect(parsed[:error]).to be_nil
    body, error = TicketDocumentsParity.unwrap_locale_root(parsed[:data], "en", "ticket_documents.en.yml")
    expect(error).to be_nil
    expect(body).to have_key("ticket_documents")
  end

  it "enforces full strict parity for every configured release-gate locale" do
    TicketDocumentsParity.effective_release_locales.each do |locale|
      doc_path = locales_dir.join("ticket_documents.#{locale}.yml")
      expect(File.exist?(doc_path)).to be(true), "missing #{doc_path}"
      doc_problems = TicketDocumentsParity.validate_document_yaml(
        english_doc_yaml,
        File.read(doc_path),
        locale: locale,
        file: doc_path.basename.to_s,
        strict_keys: true
      )
      expect(doc_problems).to eq([])

      email_path = email_locales_dir.join("#{locale}.yml")
      expect(File.exist?(email_path)).to be(true), "missing #{email_path}"
      email_problems = TicketDocumentsParity.validate_email_yaml(
        english_email_yaml,
        File.read(email_path),
        file: email_path.basename.to_s,
        strict_keys: true
      )
      expect(email_problems).to eq([])
    end
  end

  it "validates parse integrity, locale-root unwrapping, types, nonblank strings, and %{var}/%@ placeholders on committed ticket_documents.*.yml files" do
    committed_docs = Dir[locales_dir.join("ticket_documents.*.yml").to_s].sort
    non_english = committed_docs.reject { |path| File.basename(path) == "ticket_documents.en.yml" }
    expect(non_english).not_to be_empty

    non_english.each do |path|
      locale = File.basename(path)[/\Aticket_documents\.(.+)\.yml\z/, 1]
      strict = TicketDocumentsParity.effective_release_locales.include?(locale)
      problems = TicketDocumentsParity.validate_document_yaml(
        english_doc_yaml,
        File.read(path),
        locale: locale,
        file: File.basename(path),
        strict_keys: strict
      )
      expect(problems).to eq([]), "#{File.basename(path)} failed validation: #{problems.join('; ')}"
    end
  end

  it "validates parse integrity, array shape, types, nonblank strings, and %{var} placeholders on committed email_locales/*.yml files" do
    committed_emails = Dir[email_locales_dir.join("*.yml").to_s].sort.reject do |path|
      base = File.basename(path, ".yml")
      base == "en" || base.include?(".")
    end
    expect(committed_emails).not_to be_empty

    committed_emails.each do |path|
      locale = File.basename(path, ".yml")
      strict = TicketDocumentsParity.effective_release_locales.include?(locale)
      problems = TicketDocumentsParity.validate_email_yaml(
        english_email_yaml,
        File.read(path),
        file: File.basename(path),
        strict_keys: strict
      )
      expect(problems).to eq([]), "#{File.basename(path)} failed validation: #{problems.join('; ')}"
    end
  end

  describe "strict release-gate parity rules" do
    let(:sample_en_doc) do
      <<~YAML
        en:
          ticket_documents:
            pdf:
              seller_line: "Sold by %{seller} · Tickets by %{service}"
              title: "EVENT TICKET"
            wallet:
              status_change: "Ticket status: %@"
              date_change: "Event time changed to %@"
      YAML
    end

    it "passes when locale root, keys, types, nonblank strings, and %{var}/%@ placeholders match" do
      valid_ja = <<~YAML
        ja:
          ticket_documents:
            pdf:
              seller_line: "販売元：%{seller} · サービス：%{service}"
              title: "イベント入場券"
            wallet:
              status_change: "チケットの状態：%@"
              date_change: "日時が%@に変更されました"
      YAML

      expect(
        TicketDocumentsParity.validate_document_yaml(sample_en_doc, valid_ja, locale: "ja", file: "ticket_documents.ja.yml")
      ).to eq([])
    end

    it "rejects wrong or extra top-level locale root keys and malformed YAML" do
      wrong_root = sample_en_doc
      expect(
        TicketDocumentsParity.validate_document_yaml(sample_en_doc, wrong_root, locale: "ja", file: "ticket_documents.ja.yml")
      ).to eq(["ticket_documents.ja.yml: expected single top-level locale root 'ja', got [\"en\"]"])

      malformed = "ja:\n  ticket_documents:\n    pdf:\n      title: \"unterminated\n"
      problems = TicketDocumentsParity.validate_document_yaml(sample_en_doc, malformed, locale: "ja", file: "ticket_documents.ja.yml")
      expect(problems.first).to include("not valid YAML")

      duplicate = <<~YAML
        ja:
          ticket_documents:
            pdf:
              title: "イベント入場券"
              title: "重複"
      YAML
      dup_problems = TicketDocumentsParity.validate_document_yaml(sample_en_doc, duplicate, locale: "ja", file: "ticket_documents.ja.yml")
      expect(dup_problems.first).to include("duplicate key 'title'")
    end

    it "rejects missing keys, extra keys, type mismatches, and blank strings" do
      broken = <<~YAML
        ja:
          ticket_documents:
            pdf:
              seller_line: "販売元：%{seller} · サービス：%{service}"
              title: "   "
              extra_key: "余分"
            wallet:
              status_change: 42
      YAML

      problems = TicketDocumentsParity.validate_document_yaml(sample_en_doc, broken, locale: "ja", file: "ticket_documents.ja.yml")
      expect(problems).to include(
        "ticket_documents.ja.yml: ticket_documents.pdf.title must not be blank",
        "ticket_documents.ja.yml: extra key ticket_documents.pdf.extra_key",
        "ticket_documents.ja.yml: missing key ticket_documents.wallet.date_change",
        "ticket_documents.ja.yml: ticket_documents.wallet.status_change type mismatch (expected string, got number)"
      )
    end

    it "rejects missing, duplicated, or swapped %{var} and %@ placeholders" do
      bad_placeholders = <<~YAML
        ja:
          ticket_documents:
            pdf:
              seller_line: "販売元：%{seller} · %{seller}"
              title: "イベント入場券"
            wallet:
              status_change: "チケットの状態：%{service}"
              date_change: "日時が変更されました"
      YAML

      problems = TicketDocumentsParity.validate_document_yaml(sample_en_doc, bad_placeholders, locale: "ja", file: "ticket_documents.ja.yml")
      expect(problems).to include(
        a_string_including("ticket_documents.pdf.seller_line placeholder mismatch"),
        a_string_including("ticket_documents.wallet.status_change placeholder mismatch"),
        a_string_including("ticket_documents.wallet.date_change placeholder mismatch")
      )
    end

    it "rejects unsafe markup or injected URL schemes and verifies array shape in email YAML" do
      unsafe_doc = <<~YAML
        ja:
          ticket_documents:
            pdf:
              seller_line: "販売元：%{seller} · サービス：%{service}"
              title: "<script>alert(1)</script>イベント入場券"
            wallet:
              status_change: "チケットの状態：%@"
              date_change: "日時が%@に変更されました"
      YAML

      doc_problems = TicketDocumentsParity.validate_document_yaml(sample_en_doc, unsafe_doc, locale: "ja", file: "ticket_documents.ja.yml")
      expect(doc_problems).to include(a_string_including("disallowed markup tag"))

      en_email = "emails:\n  formats:\n    month_names:\n      - January\n      - February\n"
      bad_email = "emails:\n  formats:\n    month_names:\n      - 1月\n"
      email_problems = TicketDocumentsParity.validate_email_yaml(en_email, bad_email, file: "ja.yml")
      expect(email_problems).to include("ja.yml: emails.formats.month_names array length mismatch (expected 2, got 1)")
    end
  end
end

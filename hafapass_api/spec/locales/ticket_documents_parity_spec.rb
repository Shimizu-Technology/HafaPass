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
  DOCUMENT_PLACEHOLDER = /%%|(%\{\w+\}|%@)/
  EMAIL_PLACEHOLDER = /%%|(%\{\w+\})/
  UNSAFE_TAG = /<\s*(?:script|iframe|object|embed|style|svg|math)\b/i
  UNSAFE_EVENT_ATTR_NAME = /\Aon[a-z]+\z/i
  UNSAFE_SCHEME = /\A\s*(?:javascript|data|vbscript)\s*:/i
  BARE_UNSAFE_URL = /(?:^|[\s(<"'`])(?:(?:javascript|vbscript):\S|data:(?:[a-z][a-z0-9.+-]*\/[a-z0-9.+-]+(?:;[^,\s]*)*|;base64),)/i
  TAG_PATTERN = %r{<(/?)((?:[A-Za-z][A-Za-z0-9:_-]*|\d+))(\s[^<>]*?)?(/?)>}
  MARKDOWN_LINK_PATTERN = /(!?)\[([^\]]+)\]\(\s*(?:<([^>]+)>|([^)\s]+))(?:\s+(?:"[^"]*"|'[^']*'))?\s*\)/
  BARE_URL_PATTERN = %r{https?://[^\s<>()\[\]"']+}i
  VOID_HTML_TAGS = %w[area base br col embed hr img input link meta param source track wbr].freeze

  module_function

  def effective_release_locales(env = ENV, base_locales: RELEASE_GATE_LOCALES)
    rollout = env.fetch("HAFAPASS_PARITY_ROLLOUT_LOCALES", "")
      .split(",")
      .map(&:strip)
      .reject(&:empty?)
    (base_locales + rollout).uniq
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

    if en_body.keys == ["ticket_documents"] && en_body["ticket_documents"].is_a?(Hash) &&
       !(tr_body.keys == ["ticket_documents"] && tr_body["ticket_documents"].is_a?(Hash))
      return ["#{file}: expected single 'ticket_documents' mapping under '#{locale}', got #{tr_body.keys.inspect}"]
    end

    return validate_translated_safety(tr_body, file: file) unless strict_keys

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

    unless tr_parsed[:data].keys == ["emails"] && tr_parsed[:data]["emails"].is_a?(Hash)
      return ["#{file}: expected single top-level 'emails' mapping, got #{tr_parsed[:data].keys.inspect}"]
    end

    return validate_translated_safety(tr_parsed[:data], file: file) unless strict_keys

    compare_nodes(
      en_parsed[:data],
      tr_parsed[:data],
      file: file,
      strict_keys: strict_keys,
      placeholder_pattern: EMAIL_PLACEHOLDER
    )
  end

  def validate_translated_safety(node, file:, path: nil)
    problems = []
    case node
    when Hash
      node.each do |key, child|
        problems.concat(validate_translated_safety(child, file: file, path: join_path(path, key)))
      end
    when Array
      node.each_with_index do |child, index|
        problems.concat(validate_translated_safety(child, file: file, path: "#{path}[#{index}]"))
      end
    when String
      label = path || "<root>"
      problems << "#{file}: #{label} contains disallowed markup tag" if UNSAFE_TAG.match?(node)
      _, _, tr_tag_errors = extract_markup_and_links(node)
      tr_tag_errors.each { |err| problems << "#{file}: #{label} #{err}" }
    end
    problems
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

    en_placeholders = english.scan(placeholder_pattern).flatten.compact.sort
    tr_placeholders = translated.scan(placeholder_pattern).flatten.compact.sort
    if en_placeholders != tr_placeholders
      problems << "#{file}: #{label} placeholder mismatch (expected #{en_placeholders.inspect}, got #{tr_placeholders.inspect})"
    end

    if translated.gsub(/%%|%\{\w+\}/, "").include?("%{")
      problems << "#{file}: #{label} has malformed %{placeholder} syntax"
    end

    problems.concat(validate_safe_markup(english, translated, file: file, label: label))
    problems
  end

  def validate_safe_markup(english, translated, file:, label:)
    problems = []
    problems << "#{file}: #{label} contains disallowed markup tag" if UNSAFE_TAG.match?(translated)

    en_tags, en_links, = extract_markup_and_links(english)
    tr_tags, tr_links, tr_tag_errors = extract_markup_and_links(translated)
    tr_tag_errors.each { |err| problems << "#{file}: #{label} #{err}" }
    if en_tags != tr_tags
      problems << "#{file}: #{label} changed markup tags (expected #{en_tags.inspect}, got #{tr_tags.inspect})"
    end
    if en_links != tr_links
      problems << "#{file}: #{label} changed link URLs (expected #{en_links.inspect}, got #{tr_links.inspect})"
    end

    problems
  end

  def parse_tag_attributes(attrs)
    return [] if attrs.nil? || attrs.empty?

    parsed = []
    cursor = 0
    len = attrs.length
    while cursor < len
      cursor += 1 while cursor < len && attrs[cursor].match?(/\s/)
      break if cursor >= len

      name_start = cursor
      cursor += 1 while cursor < len && !attrs[cursor].match?(/[\s=\/>"'`]/)
      raw_name = attrs[name_start...cursor]
      if raw_name.empty?
        cursor += 1
        next
      end
      name = raw_name.downcase
      cursor += 1 while cursor < len && attrs[cursor].match?(/\s/)

      value = nil
      if cursor < len && attrs[cursor] == "="
        cursor += 1
        cursor += 1 while cursor < len && attrs[cursor].match?(/\s/)
        if cursor < len && (attrs[cursor] == '"' || attrs[cursor] == "'")
          quote = attrs[cursor]
          cursor += 1
          value_start = cursor
          close_index = attrs.index(quote, cursor)
          if close_index.nil?
            value = attrs[value_start..]
            cursor = len
          else
            value = attrs[value_start...close_index]
            cursor = close_index + 1
          end
        else
          value_start = cursor
          cursor += 1 while cursor < len && !attrs[cursor].match?(/[\s>]/)
          value = attrs[value_start...cursor]
        end
      end

      parsed << [name, value]
    end
    parsed
  end

  def record_link(links, slot_counts, slot_key, detail)
    seq = slot_counts[slot_key]
    slot_counts[slot_key] = seq + 1
    links << "#{slot_key}##{seq}#{detail}"
  end

  def extract_text_links(segment, context_prefix, links, slot_counts, errors)
    segment.scan(MARKDOWN_LINK_PATTERN) do |bang, _label, angle_target, bare_target|
      cleaned = (angle_target || bare_target).strip
      errors << "contains disallowed URL scheme" if UNSAFE_SCHEME.match?(cleaned)
      kind = bang == "!" ? "md-image" : "md-link"
      record_link(links, slot_counts, "#{context_prefix}#{kind}", ":#{cleaned}")
    end

    without_md = segment.gsub(MARKDOWN_LINK_PATTERN, " ")
    errors << "contains disallowed URL scheme" if BARE_UNSAFE_URL.match?(without_md)
    without_md.scan(BARE_URL_PATTERN) do |url|
      record_link(links, slot_counts, "#{context_prefix}bare", ":#{url.sub(/[.,;:!?]+\z/, '')}")
    end
  end

  def extract_markup_and_links(text)
    tags = []
    links = []
    stack = []
    errors = []
    slot_counts = Hash.new(0)
    last_index = 0

    text.scan(TAG_PATTERN) do
      match = Regexp.last_match
      closing, name, attrs, self_closing = match.captures
      before = text[last_index...match.begin(0)]
      errors << "contains malformed or unclosed markup tag" if %r{<[A-Za-z/]}.match?(before)
      context_prefix = stack.empty? ? "" : "#{stack.join('>')}>"
      extract_text_links(before, context_prefix, links, slot_counts, errors)
      last_index = match.end(0)

      tag_link_attrs = []
      parse_tag_attributes(attrs).each do |attr_name, attr_value|
        next if attr_value.nil?

        errors << "contains disallowed inline event handler on <#{name}>" if UNSAFE_EVENT_ATTR_NAME.match?(attr_name)
        next unless %w[href src].include?(attr_name)

        target = attr_value.strip
        errors << "contains disallowed URL scheme in <#{name}>" if UNSAFE_SCHEME.match?(target)
        tag_link_attrs << "#{attr_name}=#{target}"
      end
      tag_link_attrs.sort!

      is_closing = closing == "/"
      is_self_closing = self_closing == "/" || (!is_closing && VOID_HTML_TAGS.include?(name.downcase))

      if is_closing && self_closing == "/"
        errors << "contains malformed closing tag </#{name}/>"
        next
      end
      if is_closing && attrs && !attrs.strip.empty?
        errors << "contains attributes on closing tag #{match[0]}"
      end

      if is_self_closing
        tags << "#{name}/"
        record_link(links, slot_counts, "#{context_prefix}tag:#{name}/", "[#{tag_link_attrs.join(',')}]")
      elsif is_closing
        if stack.empty? || stack.last != name
          errors << "contains unbalanced closing tag </#{name}>"
        else
          stack.pop
        end
      else
        tags << name
        record_link(links, slot_counts, "#{context_prefix}tag:#{name}", "[#{tag_link_attrs.join(',')}]")
        stack << name
      end
    end

    tail = text[last_index..] || ""
    errors << "contains malformed or unclosed markup tag" if %r{<[A-Za-z/]}.match?(tail)
    tail_prefix = stack.empty? ? "" : "#{stack.join('>')}>"
    extract_text_links(tail, tail_prefix, links, slot_counts, errors)

    errors << "has unclosed markup tag <#{stack.last}>" unless stack.empty?
    [tags.sort, links.sort, errors]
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

  it "validates RELEASE_GATE_LOCALES invariants and rollout promotion merging without pinning the bootstrap list" do
    release_locales = TicketDocumentsParity::RELEASE_GATE_LOCALES
    expect(release_locales).to be_an(Array)
    expect(release_locales.uniq).to eq(release_locales)
    expect(release_locales).not_to include("en")
    expect(release_locales).to all(be_a(String).and(satisfy { |code| !code.strip.empty? }))

    expect(TicketDocumentsParity.effective_release_locales({}, base_locales: [])).to eq([])
    expect(TicketDocumentsParity.effective_release_locales({}, base_locales: %w[ja])).to eq(%w[ja])
    expect(
      TicketDocumentsParity.effective_release_locales(
        { "HAFAPASS_PARITY_ROLLOUT_LOCALES" => "ja, pt , ja" },
        base_locales: %w[ja]
      )
    ).to eq(%w[ja pt])
    expect(TicketDocumentsParity.effective_release_locales({})).to eq(release_locales)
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

  it "validates parse integrity, locale-root unwrapping, and safety (plus strict parity for enabled locales) on committed ticket_documents.*.yml files" do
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

  it "validates parse integrity, emails root structure, and safety (plus strict parity for enabled locales) on committed email_locales/*.yml files" do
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

    it "preserves markup-link target associations and rejects swapped or degraded links" do
      en_links = <<~YAML
        emails:
          links: 'Read <terms href="https://hafapass.com/terms">Terms</terms> and <privacy href="https://hafapass.com/privacy">Privacy</privacy>.'
          guide: 'See [the guide](https://hafapass.com/help).'
      YAML
      valid_reordered = <<~YAML
        emails:
          links: '<privacy href="https://hafapass.com/privacy">プライバシー</privacy>と<terms href="https://hafapass.com/terms">規約</terms>を確認してください。'
          guide: '[ガイド](https://hafapass.com/help)をご覧ください。'
      YAML
      swapped_and_degraded = <<~YAML
        emails:
          links: '<terms href="https://hafapass.com/privacy">規約</terms>と<privacy href="https://hafapass.com/terms">プライバシー</privacy>を確認してください。'
          guide: 'https://hafapass.com/helpをご覧ください。'
      YAML

      expect(TicketDocumentsParity.validate_email_yaml(en_links, valid_reordered, file: "ja.yml")).to eq([])
      problems = TicketDocumentsParity.validate_email_yaml(en_links, swapped_and_degraded, file: "ja.yml")
      expect(problems).to include(
        a_string_including("emails.links changed link URLs"),
        a_string_including("emails.guide changed link URLs")
      )
    end

    it "parses exact href/src attribute names (keeping data-href distinct), detects swapped same-parent links, and keeps translated labels editable" do
      en_yaml = <<~YAML
        emails:
          same_parent_html: '<p>Read <a href="https://hafapass.com/terms">Terms</a> and <a href="https://hafapass.com/privacy">Privacy</a>.</p>'
          same_parent_md: 'Read [Terms](https://hafapass.com/terms) and [Privacy](https://hafapass.com/privacy).'
          data_attr: '<a data-href="https://hafapass.com/meta" href="https://hafapass.com/terms" title=''href="https://hafapass.com/fake"''>Terms</a>'
          media: '<img data-src="https://hafapass.com/placeholder.png" src="https://hafapass.com/logo.png" alt="Logo" />'
      YAML
      valid_ja = <<~YAML
        emails:
          same_parent_html: '<p><a href="https://hafapass.com/terms">利用規約</a>と<a href="https://hafapass.com/privacy">プライバシーポリシー</a>をご確認ください。</p>'
          same_parent_md: '[利用規約](https://hafapass.com/terms)と[プライバシーポリシー](https://hafapass.com/privacy)をご確認ください。'
          data_attr: '<a data-href="https://hafapass.com/meta" href="https://hafapass.com/terms" title="利用規約を開く">利用規約</a>'
          media: '<img data-src="https://hafapass.com/placeholder.png" src="https://hafapass.com/logo.png" alt="ロゴ" />'
      YAML
      broken_ja = <<~YAML
        emails:
          same_parent_html: '<p><a href="https://hafapass.com/privacy">利用規約</a>と<a href="https://hafapass.com/terms">プライバシーポリシー</a>をご確認ください。</p>'
          same_parent_md: '[利用規約](https://hafapass.com/privacy)と[プライバシーポリシー](https://hafapass.com/terms)をご確認ください。'
          data_attr: '<a data-href="https://hafapass.com/terms" title="利用規約を開く">利用規約</a>'
          media: '<img data-src="https://hafapass.com/logo.png" alt="ロゴ" />'
      YAML

      expect(TicketDocumentsParity.validate_email_yaml(en_yaml, valid_ja, file: "ja.yml")).to eq([])
      problems = TicketDocumentsParity.validate_email_yaml(en_yaml, broken_ja, file: "ja.yml")
      expect(problems).to include(
        a_string_including("emails.same_parent_html changed link URLs"),
        a_string_including("emails.same_parent_md changed link URLs"),
        a_string_including("emails.data_attr changed link URLs"),
        a_string_including("emails.media changed link URLs")
      )

      moved_href = TicketDocumentsParity.validate_email_yaml(
        "emails:\n  info: '<p><a href=\"/terms\">Terms</a><a>Privacy</a></p>'\n",
        "emails:\n  info: '<p><a>利用規約</a><a href=\"/terms\">プライバシー</a></p>'\n",
        file: "ja.yml"
      )
      expect(moved_href).to include(a_string_including("emails.info changed link URLs"))

      promoted_data_href = TicketDocumentsParity.validate_email_yaml(
        "emails:\n  info: '<a data-href=\"https://hafapass.com/meta\">Info</a>'\n",
        "emails:\n  info: '<a href=\"https://hafapass.com/meta\">情報</a>'\n",
        file: "ja.yml"
      )
      expect(promoted_data_href).to include(a_string_including("emails.info changed link URLs"))
    end

    it "allows ordinary prose containing data: (e.g. Portuguese 'Nova data:' and 'Metadata:') while rejecting unsafe URL schemes in link contexts" do
      en_yaml = <<~YAML
        emails:
          rescheduled: "New date: %{date}"
          meta: "Metadata: info"
      YAML
      valid_pt = <<~YAML
        emails:
          rescheduled: "Nova data: %{date}"
          meta: "Metadata: info"
      YAML

      expect(TicketDocumentsParity.validate_email_yaml(en_yaml, valid_pt, file: "pt.yml")).to eq([])

      unsafe_cases = {
        "html href data:" => '<a href="data:text/html,hello">clique</a>',
        "html href javascript:" => '<a href="javascript:alert(1)">clique</a>',
        "markdown javascript:" => "[click](javascript:alert(1))",
        "markdown data:" => "[click](data:text/html,hello)"
      }
      unsafe_cases.each do |label, value|
        problems = TicketDocumentsParity.validate_email_yaml(
          "emails:\n  body: \"Click here\"\n",
          "emails:\n  body: '#{value}'\n",
          file: "pt.yml"
        )
        expect(problems).to include(a_string_including("disallowed URL scheme")), "expected #{label} to fail"
      end
    end

    it "rejects escaped %%{...} when English expects a real %{...} placeholder" do
      en_yaml = "emails:\n  seller: \"Sold by %{seller}\"\n"
      escaped_yaml = "emails:\n  seller: \"SYN %%{seller}\"\n"

      expect(TicketDocumentsParity.validate_email_yaml(en_yaml, escaped_yaml, file: "ja.yml"))
        .to include(a_string_including("emails.seller placeholder mismatch"))
    end

    it "allows English placeholder/type drift on disabled locales while enforcing strict parity when enabled and preserving root/safety checks" do
      updated_en_doc = <<~YAML
        en:
          ticket_documents:
            pdf:
              seller_line: "Sold by %{organizer}"
              details:
                heading: "Info"
      YAML
      stale_pt_doc = <<~YAML
        pt:
          ticket_documents:
            pdf:
              seller_line: "Vendido por %{seller}"
              details: "Texto antigo"
      YAML

      expect(
        TicketDocumentsParity.validate_document_yaml(updated_en_doc, stale_pt_doc, locale: "pt", file: "ticket_documents.pt.yml", strict_keys: false)
      ).to eq([])
      strict_doc_problems = TicketDocumentsParity.validate_document_yaml(
        updated_en_doc, stale_pt_doc, locale: "pt", file: "ticket_documents.pt.yml", strict_keys: true
      )
      expect(strict_doc_problems).to include(
        a_string_including("ticket_documents.pdf.seller_line placeholder mismatch"),
        a_string_including("ticket_documents.pdf.details type mismatch")
      )

      updated_en_email = <<~YAML
        emails:
          greeting: "Hi %{first_name}"
          details:
            line: "Updated shape"
      YAML
      stale_pt_email = <<~YAML
        emails:
          greeting: "Olá %{name}"
          details: "Formato antigo"
      YAML

      expect(
        TicketDocumentsParity.validate_email_yaml(updated_en_email, stale_pt_email, file: "pt.yml", strict_keys: false)
      ).to eq([])
      strict_email_problems = TicketDocumentsParity.validate_email_yaml(
        updated_en_email, stale_pt_email, file: "pt.yml", strict_keys: true
      )
      expect(strict_email_problems).to include(
        a_string_including("emails.greeting placeholder mismatch"),
        a_string_including("emails.details type mismatch")
      )

      # Disabled email YAML still rejects misspelled top-level root and unsafe markup/URL schemes.
      expect(
        TicketDocumentsParity.validate_email_yaml(updated_en_email, "emialz:\n  greeting: \"Olá\"\n", file: "pt.yml", strict_keys: false)
      ).to eq(["pt.yml: expected single top-level 'emails' mapping, got [\"emialz\"]"])
      expect(
        TicketDocumentsParity.validate_email_yaml(updated_en_email, "emails:\n  greeting: '<script>alert(1)</script>Olá'\n", file: "pt.yml", strict_keys: false)
      ).to include(a_string_including("disallowed markup tag"))
      expect(
        TicketDocumentsParity.validate_email_yaml(updated_en_email, "emails:\n  greeting: '[clique](data:text/html,hi)'\n", file: "pt.yml", strict_keys: false)
      ).to include(a_string_including("disallowed URL scheme"))
    end
  end
end

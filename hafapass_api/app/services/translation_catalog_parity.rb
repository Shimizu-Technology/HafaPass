# frozen_string_literal: true

require "digest"
require "json"
require "pathname"
require "psych"
require "yaml"

# Offline parsed YAML parity verifier for committed Rails locale catalogs:
# - config/email_locales/<locale>.yml (rootless YAML with top-level emails: key)
# - config/locales/ticket_documents.<locale>.yml (top-level <locale>: root key)
#
# Runs without a database, network access, file writes, or General Translation
# calls so CI, `bin/rails translations:verify_parity`, and Render's pre-deploy
# gate (`bin/release-migrate`) enforce the exact same catalog contract.
module TranslationCatalogParity
  class ParityError < StandardError; end

  # Bootstrap transition: stays empty while target locales are disabled before
  # post-Copa T8 generation/review. Once a locale is promoted here or enabled
  # via HAFAPASS_ENABLED_LOCALES / HAFAPASS_PARITY_ROLLOUT_LOCALES, missing or
  # mismatched Rails catalogs fail the check.
  RELEASE_GATE_LOCALES = [].freeze
  TARGET_LOCALES = %w[ko ja zh-Hant zh tl pt].freeze
  TRADITIONAL_CHINESE_REGIONS = %w[tw hk mo].freeze
  MANIFEST_RELATIVE_PATH = "config/translation_catalog_manifest.json"
  SHA256_HEX_PATTERN = /\A[0-9a-f]{64}\z/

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

  def normalize_locale(value)
    parts = value.to_s.strip.tr("_", "-").downcase.split("-")
    case parts.first
    when "en", "ko", "ja", "pt" then parts.first
    when "tl", "fil" then "tl"
    when "zh"
      subtags = parts.drop(1)
      return "zh" if subtags.include?("hans")
      return "zh-Hant" if subtags.include?("hant") || subtags.intersect?(TRADITIONAL_CHINESE_REGIONS)

      "zh"
    end
  end

  def parse_locale_list(raw)
    Array(raw).flat_map { |item| item.to_s.split(",") }
      .map(&:strip)
      .reject(&:empty?)
  end

  def effective_release_locales(env: ENV, base_locales: RELEASE_GATE_LOCALES, locales: nil)
    raw_sources = parse_locale_list(base_locales) +
      parse_locale_list(env["HAFAPASS_PARITY_ROLLOUT_LOCALES"]) +
      parse_locale_list(env["HAFAPASS_ENABLED_LOCALES"]) +
      parse_locale_list(locales)

    raw_sources
      .filter_map { |code| normalize_locale(code) }
      .reject { |code| code == "en" }
      .uniq
  end

  def verify(api_root: File.expand_path("../..", __dir__), env: ENV, base_locales: RELEASE_GATE_LOCALES, locales: nil)
    root = Pathname.new(api_root).expand_path
    locales_dir = root.join("config/locales")
    email_locales_dir = root.join("config/email_locales")

    problems = []
    explicit_locales = parse_locale_list(locales) + parse_locale_list(env["HAFAPASS_PARITY_ROLLOUT_LOCALES"])
    explicit_locales.each do |raw_code|
      normalized = normalize_locale(raw_code)
      if normalized.nil?
        problems << "unsupported locale '#{raw_code}' requested for parity verification"
      end
    end

    release_locales = effective_release_locales(env: env, base_locales: base_locales, locales: locales)

    en_email_path = email_locales_dir.join("en.yml")
    en_doc_path = locales_dir.join("ticket_documents.en.yml")

    english_email_yaml = nil
    if !File.exist?(en_email_path)
      problems << "#{en_email_path}: missing English email source"
    else
      english_email_yaml = File.read(en_email_path)
      en_email_parsed = safe_parse_yaml(english_email_yaml, "config/email_locales/en.yml")
      if en_email_parsed[:error]
        problems << en_email_parsed[:error]
      elsif !(en_email_parsed[:data].keys == ["emails"] && en_email_parsed[:data]["emails"].is_a?(Hash))
        problems << "config/email_locales/en.yml: expected single top-level 'emails' mapping"
      end
    end

    english_doc_yaml = nil
    if !File.exist?(en_doc_path)
      problems << "#{en_doc_path}: missing English ticket document source"
    else
      english_doc_yaml = File.read(en_doc_path)
      en_doc_parsed = safe_parse_yaml(english_doc_yaml, "config/locales/ticket_documents.en.yml")
      if en_doc_parsed[:error]
        problems << en_doc_parsed[:error]
      else
        en_body, en_err = unwrap_locale_root(en_doc_parsed[:data], "en", "config/locales/ticket_documents.en.yml")
        if en_err
          problems << en_err
        elsif !(en_body.keys == ["ticket_documents"] && en_body["ticket_documents"].is_a?(Hash))
          problems << "config/locales/ticket_documents.en.yml: expected single 'ticket_documents' mapping under 'en'"
        end
      end
    end

    manifest = load_manifest(root)
    problems << manifest[:error] if manifest[:error]

    if english_email_yaml && english_doc_yaml
      if !release_locales.empty? && !manifest[:exists]
        problems << "#{MANIFEST_RELATIVE_PATH}: missing translation catalog approval manifest for enabled locales (#{release_locales.join(', ')})"
      end

      release_locales.each do |locale|
        email_path = email_locales_dir.join("#{locale}.yml")
        if !File.exist?(email_path)
          problems << "config/email_locales/#{locale}.yml: missing required release locale email catalog"
        else
          problems.concat(
            validate_email_yaml(
              english_email_yaml,
              File.read(email_path),
              file: "config/email_locales/#{locale}.yml",
              strict_keys: true
            )
          )
        end

        doc_path = locales_dir.join("ticket_documents.#{locale}.yml")
        if !File.exist?(doc_path)
          problems << "config/locales/ticket_documents.#{locale}.yml: missing required release locale document catalog"
        else
          problems.concat(
            validate_document_yaml(
              english_doc_yaml,
              File.read(doc_path),
              locale: locale,
              file: "config/locales/ticket_documents.#{locale}.yml",
              strict_keys: true
            )
          )
        end

        if manifest[:data]
          problems.concat(
            validate_manifest_locale(
              manifest[:data],
              locale: locale,
              en_email_path: en_email_path,
              en_doc_path: en_doc_path,
              email_path: email_path,
              doc_path: doc_path
            )
          )
        end
      end

      (TARGET_LOCALES - release_locales).each do |locale|
        email_path = email_locales_dir.join("#{locale}.yml")
        if !File.exist?(email_path)
          problems << "config/email_locales/#{locale}.yml: missing committed email catalog"
        else
          problems.concat(
            validate_email_yaml(
              english_email_yaml,
              File.read(email_path),
              file: "config/email_locales/#{locale}.yml",
              strict_keys: false
            )
          )
        end

        doc_path = locales_dir.join("ticket_documents.#{locale}.yml")
        next unless File.exist?(doc_path)

        problems.concat(
          validate_document_yaml(
            english_doc_yaml,
            File.read(doc_path),
            locale: locale,
            file: "config/locales/ticket_documents.#{locale}.yml",
            strict_keys: false
          )
        )
      end
    end

    {
      ok: problems.empty?,
      release_locales: release_locales,
      checked_target_locales: TARGET_LOCALES,
      problems: problems
    }
  end

  def verify!(**kwargs)
    result = verify(**kwargs)
    return result if result[:ok]

    raise ParityError, "Rails translation catalog parity failed:\n- #{result[:problems].join("\n- ")}"
  end

  def validate_document_yaml(english_yaml, translated_yaml, locale:, file:, strict_keys: true)
    en_parsed = safe_parse_yaml(english_yaml, "ticket_documents.en.yml")
    return [en_parsed[:error]] if en_parsed[:error]

    en_body, en_err = unwrap_locale_root(en_parsed[:data], "en", "ticket_documents.en.yml")
    return [en_err] if en_err

    unless en_body.keys == ["ticket_documents"] && en_body["ticket_documents"].is_a?(Hash)
      return ["ticket_documents.en.yml: expected single 'ticket_documents' mapping under 'en', got #{en_body.keys.inspect}"]
    end

    tr_parsed = safe_parse_yaml(translated_yaml, file)
    return [tr_parsed[:error]] if tr_parsed[:error]

    tr_body, tr_err = unwrap_locale_root(tr_parsed[:data], locale, file)
    return [tr_err] if tr_err

    unless tr_body.keys == ["ticket_documents"] && tr_body["ticket_documents"].is_a?(Hash)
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
  rescue Psych::Exception => e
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

    return ["#{file}: #{label} must not be blank"] if !english.strip.empty? && translated.strip.empty?
    return ["#{file}: #{label} must stay empty to match English"] if english.empty? && !translated.empty?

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

  def sha256_file(path)
    return nil unless File.exist?(path)

    Digest::SHA256.file(path).hexdigest
  end

  def load_manifest(root)
    manifest_path = root.join(MANIFEST_RELATIVE_PATH)
    return { exists: false, data: nil, error: nil } unless File.exist?(manifest_path)

    parsed = JSON.parse(File.read(manifest_path))
    unless parsed.is_a?(Hash) && parsed["version"] == 1 && parsed["locales"].is_a?(Hash)
      return {
        exists: true,
        data: nil,
        error: "#{MANIFEST_RELATIVE_PATH}: expected JSON object with version 1 and 'locales' mapping"
      }
    end

    { exists: true, data: parsed, error: nil }
  rescue JSON::ParserError => e
    { exists: true, data: nil, error: "#{MANIFEST_RELATIVE_PATH}: not valid JSON (#{e.message.lines.first&.strip})" }
  end

  def validate_manifest_locale(manifest_data, locale:, en_email_path:, en_doc_path:, email_path:, doc_path:)
    entry = manifest_data.dig("locales", locale)
    unless entry.is_a?(Hash)
      return [
        "#{MANIFEST_RELATIVE_PATH}: missing approval manifest entry for enabled locale '#{locale}' " \
        "(run Sync Translations or --approve-locales=#{locale} after review)"
      ]
    end

    sources = entry["sources"]
    targets = entry["targets"]
    unless sources.is_a?(Hash) && targets.is_a?(Hash)
      return ["#{MANIFEST_RELATIVE_PATH}: locale '#{locale}' entry must include 'sources' and 'targets' mappings"]
    end

    problems = []
    {
      "email_en_yml" => en_email_path,
      "documents_en_yml" => en_doc_path
    }.each do |key, path|
      actual = sha256_file(path)
      next unless actual

      expected = sources[key]
      if !expected.is_a?(String) || !SHA256_HEX_PATTERN.match?(expected)
        problems << "#{MANIFEST_RELATIVE_PATH}: locale '#{locale}' is missing valid SHA-256 hash for source '#{key}'"
      elsif expected != actual
        problems << "#{MANIFEST_RELATIVE_PATH}: locale '#{locale}' is stale — English source '#{key}' changed since last sync/approval " \
                    "(run Sync Translations or --approve-locales=#{locale} after review)"
      end
    end

    {
      "email_yml" => email_path,
      "documents_yml" => doc_path
    }.each do |key, path|
      actual = sha256_file(path)
      next unless actual

      expected = targets[key]
      if !expected.is_a?(String) || !SHA256_HEX_PATTERN.match?(expected)
        problems << "#{MANIFEST_RELATIVE_PATH}: locale '#{locale}' is missing valid SHA-256 hash for target '#{key}'"
      elsif expected != actual
        problems << "#{MANIFEST_RELATIVE_PATH}: locale '#{locale}' target '#{key}' was modified without updating the approval manifest " \
                    "(re-sync or run --approve-locales=#{locale} after review)"
      end
    end

    problems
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

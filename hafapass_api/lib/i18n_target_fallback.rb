# frozen_string_literal: true

require "yaml"

# Runtime locale-fallback guards for non-English API catalogs and
# Traditional Chinese fallback routing:
# - Traditional Chinese ("zh-Hant") falls back directly to English (:en), never
#   through Simplified Chinese (:zh).
# - Shared placeholder parity (%%-safe %{...} / %<...> interpolation tokens with
#   exact duplicate counts, reserved I18n key rejection, and Apple Wallet %@
#   format-specifier counts) is enforced at load time for email and document
#   target catalogs and reused by render-time guards.
# - Empty, unreadable, malformed, blank-valued, foreign-rooted, or placeholder-
#   mismatched target document YAML files (ticket_documents.<locale>.yml and
#   non-English entries in receipt_dates.yml) degrade cleanly to English instead
#   of raising I18n::InvalidLocaleData / I18n::MissingInterpolationArgument /
#   I18n::ReservedInterpolationKey or dropping values. English source catalogs
#   stay strict.
module I18nTargetFallback
  TARGET_LOCALES = %w[ja ko zh zh-Hant tl pt].freeze
  TARGET_DOCUMENT_FILENAME = /\Aticket_documents\.(#{TARGET_LOCALES.map { |locale| Regexp.escape(locale) }.join("|")})\.ya?ml\z/
  RECEIPT_DATES_FILENAME = /\Areceipt_dates\.ya?ml\z/
  DEFAULT_TICKET_DOCUMENTS_EN_PATH = File.expand_path("../config/locales/ticket_documents.en.yml", __dir__)
  PLACEHOLDER_PATTERN = /%%|(%\{[\w|]+\}|%<\w+>(?:[^\d]*?\d*\.?\d*[bBdiouxXeEfgGcps])?|%@)/
  BLANK_STRING_PATTERN = /\A[[:space:]]*\z/

  module SafeYamlLoader
    private

    def load_yml(filename)
      basename = File.basename(filename.to_s)
      if (match = TARGET_DOCUMENT_FILENAME.match(basename))
        begin
          data, keys_symbolized = super
        rescue I18n::InvalidLocaleData
          return [{}, true]
        end
        return [{}, true] unless data.is_a?(Hash)

        english_tree = I18nTargetFallback.english_ticket_documents_tree(filename, symbolize_names: keys_symbolized)
        [
          I18nTargetFallback.sanitize_target_document(data, target_locale: match[1], english_tree: english_tree),
          keys_symbolized
        ]
      elsif RECEIPT_DATES_FILENAME.match?(basename)
        data, keys_symbolized = super
        return [data, keys_symbolized] unless data.is_a?(Hash)

        [I18nTargetFallback.sanitize_non_english_roots(data), keys_symbolized]
      else
        super
      end
    end
    alias_method :load_yaml, :load_yml
  end

  module_function

  def extract_placeholders(text)
    return [] unless text.is_a?(String)

    text.scan(PLACEHOLDER_PATTERN).filter_map(&:first).sort
  end

  def reserved_placeholder?(text)
    return false unless text.is_a?(String)
    return true if text.match?(I18n.reserved_keys_pattern)

    extract_placeholders(text).any? do |token|
      key = token[/\A%[<{]([\w|]+)[>}]/, 1]
      key && I18n::RESERVED_KEYS.include?(key.to_sym)
    end
  end

  def blank_string?(text)
    !text.is_a?(String) || text.match?(BLANK_STRING_PATTERN)
  end

  def compatible_string?(english, translated)
    return false unless english.is_a?(String) && translated.is_a?(String)
    return false if blank_string?(translated)
    return false if reserved_placeholder?(translated)

    extract_placeholders(translated) == extract_placeholders(english)
  end

  # Render-time lookup for buyer documents: the target string when it is
  # present, non-blank (including Unicode whitespace) and keeps the English
  # placeholders, otherwise the English source. Never returns a
  # "translation missing" marker for keys that exist in English.
  def translate(key, locale:, **params)
    english = I18n.t(key, locale: :en, default: nil)
    return I18n.t(key, locale: :en, **params) unless english.is_a?(String)

    target_locale = locale.presence&.to_sym || :en
    localized = if target_locale != :en && I18n.exists?(key, target_locale, fallback: false)
      I18n.t(key, locale: target_locale, default: "")
    end
    template = compatible_string?(english, localized) ? localized : english
    params.empty? ? template : I18n.interpolate(template, params)
  rescue I18n::MissingInterpolationArgument, I18n::ReservedInterpolationKey
    I18n.t(key, locale: :en, **params)
  end

  def compatible_tree(english, translated)
    case english
    when Hash
      return {} unless translated.is_a?(Hash)

      english.each_with_object({}) do |(key, value), kept|
        next unless translated.key?(key)

        result = compatible_tree(value, translated[key])
        kept[key] = result unless result.nil? || result == {}
      end
    when Array
      if translated.is_a?(Array) && translated.length == english.length &&
          english.zip(translated).all? { |en_item, tr_item| compatible_string?(en_item, tr_item) }
        translated
      end
    when String
      translated if compatible_string?(english, translated)
    end
  end

  def english_ticket_documents_tree(target_filename, symbolize_names: true)
    dir = File.dirname(target_filename.to_s)
    candidates = [
      File.join(dir, "ticket_documents.en.yml"),
      File.join(dir, "ticket_documents.en.yaml"),
      DEFAULT_TICKET_DOCUMENTS_EN_PATH
    ].uniq
    en_path = candidates.find { |path| File.file?(path) }
    return nil unless en_path

    data = YAML.safe_load_file(en_path, symbolize_names: symbolize_names)
    return nil unless data.is_a?(Hash)

    symbolize_names ? data[:en] : data["en"]
  rescue Psych::Exception, SystemCallError
    nil
  end

  def sanitize_target_document(data, target_locale:, english_tree:)
    return {} unless data.is_a?(Hash) && english_tree.is_a?(Hash)

    data.each_with_object({}) do |(locale, tree), clean|
      next unless locale.to_s == target_locale.to_s

      sanitized = compatible_tree(english_tree, tree)
      clean[locale] = sanitized unless sanitized.nil? || sanitized == {}
    end
  end

  def sanitize_non_english_roots(data)
    english_tree = data[:en] || data["en"]
    data.each_with_object({}) do |(locale, tree), clean|
      if locale.to_s == "en"
        clean[locale] = tree
      else
        sanitized = english_tree.is_a?(Hash) ? compatible_tree(english_tree, tree) : sanitize_tree(tree)
        clean[locale] = sanitized unless sanitized.nil? || sanitized == {}
      end
    end
  end

  def sanitize_tree(value)
    case value
    when Hash
      value.each_with_object({}) do |(key, entry), clean|
        sanitized = sanitize_tree(entry)
        clean[key] = sanitized unless sanitized.nil? || sanitized == {}
      end
    when String
      value unless blank_string?(value) || reserved_placeholder?(value)
    when Array
      value if value.any? && value.all? { |item| item.is_a?(String) && !blank_string?(item) && !reserved_placeholder?(item) }
    end
  end

  def install!
    I18n::Backend::Simple.prepend(SafeYamlLoader) unless I18n::Backend::Simple < SafeYamlLoader
    configure_fallbacks!
  end

  def configure_fallbacks!
    return unless I18n.respond_to?(:fallbacks) && I18n.fallbacks

    I18n.fallbacks[:"zh-Hant"] = [:"zh-Hant", :en]
  end
end

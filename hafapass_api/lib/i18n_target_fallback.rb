# frozen_string_literal: true

# Runtime locale-fallback guards for non-English API document catalogs and
# Traditional Chinese fallback routing:
# - Traditional Chinese ("zh-Hant") falls back directly to English (:en), never
#   through Simplified Chinese (:zh).
# - Empty, unreadable, malformed, or blank-valued target document YAML files
#   (ticket_documents.<locale>.yml and non-English entries in receipt_dates.yml)
#   degrade cleanly to English instead of raising I18n::InvalidLocaleData or
#   returning blank strings. English source catalogs stay strict.
module I18nTargetFallback
  TARGET_LOCALES = %w[ja ko zh zh-Hant tl pt].freeze
  TARGET_DOCUMENT_FILENAME = /\Aticket_documents\.(?:#{TARGET_LOCALES.map { |locale| Regexp.escape(locale) }.join("|")})\.ya?ml\z/
  RECEIPT_DATES_FILENAME = /\Areceipt_dates\.ya?ml\z/

  module SafeYamlLoader
    private

    def load_yml(filename)
      basename = File.basename(filename.to_s)
      if TARGET_DOCUMENT_FILENAME.match?(basename)
        begin
          data, keys_symbolized = super
        rescue I18n::InvalidLocaleData
          return [{}, true]
        end
        return [{}, true] unless data.is_a?(Hash)

        [I18nTargetFallback.sanitize_non_english_roots(data), keys_symbolized]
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

  def sanitize_non_english_roots(data)
    data.each_with_object({}) do |(locale, tree), clean|
      if locale.to_s == "en"
        clean[locale] = tree
      else
        sanitized = sanitize_tree(tree)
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
      value unless value.strip.empty?
    when Array
      value if value.any? && value.all? { |item| item.is_a?(String) && !item.strip.empty? }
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

# frozen_string_literal: true

# Loads buyer email copy from config/email_locales/<locale>.yml (evaluated by
# I18n as part of config.i18n.load_path, so it reloads like any locale file).
#
# Those files have no locale root key: the `gt` CLI translates the values of
# en.yml into the other files without touching keys, and the file name says
# which language it is. A translated string is ignored, so English is used
# instead, when it does not keep exactly the English placeholders (skipping
# escaped %% sequences and rejecting reserved I18n interpolation keys), or a
# list does not keep the English length.
require "yaml"
require_relative "../../lib/i18n_target_fallback" unless defined?(I18nTargetFallback)

directory = File.expand_path("../email_locales", File.dirname(__FILE__))
english = YAML.safe_load_file(File.join(directory, "en.yml"))
Dir[File.join(directory, "*.yml")].sort.each_with_object({ en: english }) do |path, all|
  locale = File.basename(path, ".yml")
  next if locale == "en" || locale.include?(".") # en.metadata.yml holds translator context only

  loaded = begin
    YAML.safe_load_file(path) || {}
  rescue Psych::Exception, SystemCallError
    {}
  end
  all[locale.to_sym] = I18nTargetFallback.compatible_tree(english, loaded)
end

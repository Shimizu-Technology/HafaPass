# frozen_string_literal: true

require_relative "../../lib/i18n_target_fallback"

I18nTargetFallback.install!

# Run after Rails' I18n::Railtie initializes I18n.fallbacks so zh-Hant always
# falls back directly to English in development, test, staging, and production.
Rails.application.config.after_initialize do
  I18nTargetFallback.configure_fallbacks!
end

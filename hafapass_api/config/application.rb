require_relative "boot"

require "rails"
require "active_model/railtie"
require "active_record/railtie"
require "active_job/railtie"
require "action_controller/railtie"
require "action_mailer/railtie"
require "action_view/railtie"

Bundler.require(*Rails.groups)
require_relative "runtime_configuration"
require_relative "../lib/order_recovery_body_limit"
require_relative "../lib/roster_import_body_limit"
require_relative "../lib/sponsor_claim_body_limit"

module HafapassApi
  class Application < Rails::Application
    config.load_defaults 8.0
    config.autoload_lib(ignore: %w[assets tasks i18n_target_fallback.rb])
    config.api_only = true

    # Production jobs must be durable and processed by the separately deployed
    # Sidekiq worker. Development may use the in-process adapter when Redis is
    # intentionally absent; tests configure Active Job's test adapter.
    config.active_job.queue_adapter = if Rails.env.test?
      :test
    elsif RuntimeConfiguration.solid_queue?
      :solid_queue
    elsif Rails.env.development? && ENV["REDIS_URL"].blank?
      :async
    else
      :sidekiq
    end

    # Languages for buyer-facing copy (see AppLocale and docs/TRANSLATIONS.md).
    # Anything missing in a language falls back to English.
    config.i18n.available_locales = %i[en ko ja zh-Hant zh tl pt]
    config.i18n.default_locale = :en
    config.i18n.fallbacks = [:en]

    # Enforce the order-recovery 16 KB body limit before Rack::Attack and
    # before Rails parses request parameters.
    config.middleware.insert_before Rack::Head, OrderRecoveryBodyLimit
    # Enforce the bounded 5.5 MiB multipart body limit on roster CSV preview uploads
    # before Rack/Rails parses multipart parameters or writes temp files.
    config.middleware.insert_before ActionDispatch::ShowExceptions, RosterImportBodyLimit::NoStore
    config.middleware.insert_before Rack::Head, RosterImportBodyLimit

    # Enable Rack::Attack for rate limiting
    config.middleware.use Rack::Attack
    # Enforce bounded body limits and valid JSON/form bodies on public sponsor
    # claim endpoints after Rack::Attack IP throttles (so over-budget IPs get
    # 429 without reading or parsing bodies) and before Rails param parsing.
    config.middleware.insert_after Rack::Attack, SponsorClaimBodyLimit
  end
end

# frozen_string_literal: true

require_relative "../../app/services/translation_catalog_parity"

namespace :translations do
  desc "Verify committed Rails email and ticket document catalogs offline against enabled release locales"
  task :verify_parity do
    result = TranslationCatalogParity.verify(
      api_root: File.expand_path("../..", __dir__),
      env: ENV,
      locales: ENV["LOCALES"]
    )

    if result[:ok]
      enabled = result[:release_locales].empty? ? "en-only (bootstrap)" : result[:release_locales].join(", ")
      puts "Rails translation catalog parity passed (strict release locales: #{enabled})."
    else
      warn "Rails translation catalog parity failed:"
      result[:problems].each { |problem| warn "- #{problem}" }
      exit 1
    end
  end
end

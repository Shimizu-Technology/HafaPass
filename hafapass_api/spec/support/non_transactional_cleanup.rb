# frozen_string_literal: true

# Non-transactional specs commit real rows across connections. Hand-maintained
# per-file TRUNCATE lists regularly miss independent tables (organizations,
# venues, site_settings, webhook_rejection_counts, public_cache_generations,
# runtime_*, solid_queue_*), leaking rows into later specs in the same process.
# After every non-transactional example finishes (including its own after and
# around ensure blocks), truncate every application table cleanly.
module NonTransactionalCleanup
  EXCLUDED_TABLES = %w[schema_migrations ar_internal_metadata].freeze

  module_function

  def truncate_all!
    database = ActiveRecord::Base.connection_db_config.database
    unless Rails.env.test? && database.end_with?("_test")
      raise "NonTransactionalCleanup requires an isolated _test database (got #{database.inspect})"
    end

    ActiveRecord::Base.connection_pool.with_connection(prevent_permanent_checkout: true) do |connection|
      tables = connection.tables - EXCLUDED_TABLES
      next if tables.empty?

      quoted = tables.map { |table| connection.quote_table_name(table) }.join(", ")
      connection.transaction do
        connection.execute("SET LOCAL lock_timeout = '5s'")
        connection.execute("SET LOCAL hafapass.audit_truncate = 'on'")
        connection.execute("TRUNCATE TABLE #{quoted} RESTART IDENTITY CASCADE")
      end
    end
  end
end

RSpec.configure do |config|
  config.around(:each) do |example|
    example.run
  ensure
    if defined?(use_transactional_tests) && !use_transactional_tests
      NonTransactionalCleanup.truncate_all!
    end
  end
end

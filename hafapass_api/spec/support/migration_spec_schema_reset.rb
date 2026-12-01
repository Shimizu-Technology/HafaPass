# frozen_string_literal: true

# Specs that run DDL against live test tables (migration specs and non-migration
# specs that alter columns, constraints, or tables) can invalidate PostgreSQL's
# server-side prepared statement plans, even when a transactional example rolls
# the DDL back. Clearing prepared statements, disconnecting pooled connections,
# clearing the pool schema cache, and reloading model column info both before
# and after each :migration_spec example prevents PreparedStatementCacheExpired
# ("cached plan must not change result type") inside and across spec files.
module MigrationSpecSchemaReset
  module_function

  def reset!
    ActiveRecord::Base.connection_handler.each_connection_pool do |pool|
      pool.reap
      pool.connections.each do |connection|
        connection.clear_cache! unless connection.transaction_open?
      rescue StandardError
        nil
      end
      pool.disconnect!
      pool.schema_cache.clear!
    end
    ActiveRecord::Base.descendants.each do |model|
      model.reset_column_information unless model.abstract_class?
    end
  end
end

RSpec.configure do |config|
  config.define_derived_metadata(file_path: %r{/spec/migrations/}) { |metadata| metadata[:migration_spec] = true }

  config.around(:each, :migration_spec) do |example|
    MigrationSpecSchemaReset.reset!
    example.run
  ensure
    MigrationSpecSchemaReset.reset!
  end
end

# frozen_string_literal: true

# Migration specs run their DDL against the live test tables. Dropping and
# re-adding a column changes the table's row type, even when the example's
# transaction rolls the DDL back. A statement another example prepared on a
# pooled connection then fails with "cached plan must not change result
# type" (PreparedStatementCacheExpired) in a later spec file in the same
# process. After each migration spec file, deallocate every prepared
# statement, reconnect the pool and reload column information.
RSpec.configure do |config|
  config.define_derived_metadata(file_path: %r{/spec/migrations/}) { |metadata| metadata[:migration_spec] = true }

  config.after(:context, :migration_spec) do
    ActiveRecord::Base.connection_pool.connections.each(&:clear_cache!)
    ActiveRecord::Base.connection_pool.disconnect!
    ActiveRecord::Base.descendants.each do |model|
      model.reset_column_information unless model.abstract_class?
    end
  end
end

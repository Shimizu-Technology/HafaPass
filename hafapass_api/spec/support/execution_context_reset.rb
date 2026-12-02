# frozen_string_literal: true

# Streaming response specs that raise mid-body under Rack::Test skip
# Rack::BodyProxy#close, leaving a live Rails executor/reloader instance in
# IsolatedExecutionState. When the next request calls run!(reset: true), that
# stale instance completes and pops ActiveSupport::ExecutionContext on an empty
# stack, setting current_attributes_instances to nil and crashing CurrentAttributes
# lookups (e.g. AuditContext). Complete any leaked wrapper first, then clear
# the execution context after every example.
RSpec.configure do |config|
  config.around(:each) do |example|
    example.run
  ensure
    [Rails.application.executor, Rails.application.reloader].each do |wrapper|
      leaked = ActiveSupport::IsolatedExecutionState.delete(wrapper.active_key)
      leaked&.complete!
    end
    ActiveSupport::ExecutionContext.clear
  end
end

# frozen_string_literal: true

# Always restore stubbed clocks after every example, even in example groups
# that do not run MinitestLifecycleAdapter#after_teardown.
RSpec.configure do |config|
  config.after do
    travel_back if respond_to?(:travel_back)
  end
end

# frozen_string_literal: true

# The rejected-webhook counter buffers in memory per process; start and end
# every example clean. Stub schedule_trailing_flush unconditionally so specs
# that stub Rails.env to "production" cannot spawn detached 10-second flush
# threads that later check out pool connections or commit rows outside another
# example's transaction.
RSpec.configure do |config|
  config.before do
    Operations::WebhookRejections.reset!
    allow(Operations::WebhookRejections).to receive(:schedule_trailing_flush)
  end

  config.after do
    Operations::WebhookRejections.reset!
  end
end

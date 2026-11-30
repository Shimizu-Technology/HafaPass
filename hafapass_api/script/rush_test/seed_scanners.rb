# frozen_string_literal: true

# Seeds N synthetic door-scanner staff users (default 5) into an ISOLATED copy,
# linked to Clerk users and active sessions in the Clerk development instance.
#
#   cd hafapass_api            # on Render: the shell already starts in /app
#   HAFAPASS_RUSH_TARGET=<api host> RUSH_EVENT_IDS=12,13 bin/rails runner script/rush_test/seed_scanners.rb
#
# Optional environment:
#   SCANNER_COUNT   - number of scanner staff accounts to create (default 5, max 25)
#   RUSH_EVENT_IDS  - comma-separated [LOAD TEST] event IDs (default: all [LOAD TEST] events in rush-test-org)
#   RUSH_RUN_TAG    - short tag for synthetic emails (default: UTC timestamp)
#   RUSH_OUT        - optional file path to write the JSON output
#
# Requires CLERK_SECRET_KEY (sk_test_...) in the environment; refuses sk_live_.
# Safe by construction: runs the same RushTest::Guard checks as seed_fixture.rb.
require "json"
require_relative "guard"
require_relative "scanner_provisioner"

RushTest::Guard.check_environment!
RushTest::Guard.check_no_real_data!

count = Integer(ENV.fetch("SCANNER_COUNT", RushTest::ScannerProvisioner::DEFAULT_COUNT.to_s))
event_ids = ENV.fetch("RUSH_EVENT_IDS", "").split(",").map(&:strip).reject(&:empty?)
run_tag = ENV["RUSH_RUN_TAG"]

client = RushTest::ClerkDevClient.new(
  secret_key: ENV["CLERK_SECRET_KEY"],
  publishable_key: ENV["CLERK_PUBLISHABLE_KEY"]
)
provisioner = RushTest::ScannerProvisioner.new(clerk_client: client)
output = provisioner.seed!(count: count, event_ids: event_ids, run_tag: run_tag)

formatted = JSON.pretty_generate(output)
puts formatted
File.write(ENV["RUSH_OUT"], "#{formatted}\n") if ENV["RUSH_OUT"].to_s.strip != ""

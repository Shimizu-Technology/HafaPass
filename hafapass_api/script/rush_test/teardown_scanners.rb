# frozen_string_literal: true

# Deletes synthetic load-test scanner users created in the Clerk development
# instance by seed_scanners.rb and revokes their scanner access in the isolated DB.
#
#   cd hafapass_api            # on Render: the shell already starts in /app
#   HAFAPASS_RUSH_TARGET=<api host> CLERK_USER_IDS=user_1,user_2 bin/rails runner script/rush_test/teardown_scanners.rb
#
# If CLERK_USER_IDS is omitted, finds synthetic load-scanner-*+clerk_test@example.com users
# in the isolated database (optionally scoped by RUSH_RUN_TAG).
# Always refuses sk_live_ keys and refuses to delete any Clerk user without the
# load-scanner synthetic email and hafapass_rush_test metadata marker.
require "json"
require_relative "guard"
require_relative "scanner_provisioner"

RushTest::Guard.check_environment!

clerk_user_ids = ENV.fetch("CLERK_USER_IDS", "").split(",").map(&:strip).reject(&:empty?)
run_tag = ENV["RUSH_RUN_TAG"]

client = RushTest::ClerkDevClient.new(
  secret_key: ENV["CLERK_SECRET_KEY"],
  publishable_key: ENV["CLERK_PUBLISHABLE_KEY"]
)
provisioner = RushTest::ScannerProvisioner.new(clerk_client: client)
result = provisioner.teardown!(clerk_user_ids: clerk_user_ids, run_tag: run_tag)

puts JSON.pretty_generate(result)
exit(result[:refused].empty? && result[:errors].empty? ? 0 : 1)

# frozen_string_literal: true

module Admissions
  # These methods run after the admission prefix and the ticket lock.
  module LegacyIdPrompt
    MAX_LIFETIME = 10.minutes

    module_function

    def for_scan(device, ticket, scope, now:)
      prompts = DoorIdPrompt.unconsumed.where(scanner_device_id: device.id, ticket_id: ticket.id)
      prompts.where(expires_at: ..now).delete_all
      return unless scope

      prompts.find_by(credential_hash: scope.fetch("credential_hash"), rule_version: scope.fetch("rule_version"),
        service_day: scope.fetch("service_day"))
    end

    def issue(device, ticket, scope, current:, required:, now:)
      unless required
        current&.destroy!
        return
      end
      return if current

      DoorIdPrompt.create!(event: device.event, scanner_device: device, ticket: ticket,
        **scope.symbolize_keys, issued_at: now,
        expires_at: [now + MAX_LIFETIME, IdEvidence.service_day_ends_at(device.event, now)].min)
    end
  end
end

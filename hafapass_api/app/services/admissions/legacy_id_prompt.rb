# frozen_string_literal: true

module Admissions
  # These methods run after the admission prefix and the ticket lock.
  module LegacyIdPrompt
    MAX_LIFETIME = 10.minutes

    module_function

    def prune_before(now)
      # An older press can look live after a delayed send. Preserve the
      # previous boundary through both existing timestamp tolerances.
      now - Reconciler::FUTURE_TOLERANCE - Reconciler::LIVE_SCAN_TOLERANCE
    end

    def for_scan(device, ticket, scope, now:)
      prompts = for_ticket(device, ticket)
      cutoff = prune_before(now)
      prompts.unconsumed.where(expires_at: ...cutoff).lock.each { |prompt| discard(prompt, now: now) }
      prompts.outstanding.where(expires_at: cutoff..now).lock.each { |prompt| prompt.update!(retired_at: now) }
      return unless scope

      prompts.outstanding.find_by(scope)
    end

    def issue(device, ticket, scope, current:, required:, now:)
      unless required
        current&.update!(retired_at: now)
        return
      end
      return if current

      recent = for_ticket(device, ticket).where(credential_hash: scope.fetch("credential_hash"), expires_at: prune_before(now)..)
      # An open prompt under the superseded rule is also a possible source
      # for an untyped confirmation. It stopped authorizing at the latest now.
      previous_end = recent.where(scope).or(recent.unconsumed)
        .maximum(Arel.sql("LEAST(expires_at, retired_at, consumed_at, ?)", now))
      DoorIdPrompt.create!(event: device.event, scanner_device: device, ticket: ticket,
        **scope.symbolize_keys, issued_at: now,
        expires_at: [now + MAX_LIFETIME, IdEvidence.service_day_ends_at(device.event, now)].min,
        previous_prompt_ended_at: previous_end)
    end

    def for_ticket(device, ticket)
      DoorIdPrompt.where(event_id: device.event_id, scanner_device_id: device.id, ticket_id: ticket.id)
    end

    def discard(prompt, now:)
      # Scanning already owns the ticket. Never wait for retention, which
      # takes the global advisory lock before accessing tickets.
      removed = LegalHold.with_retention_lock(wait: false) do
        unless prompt.protected_from_pruning?
          prompt.destroy!
          true
        end
      end
      prompt.update!(retired_at: now) unless removed || prompt.retired_at?
    end
  end
end

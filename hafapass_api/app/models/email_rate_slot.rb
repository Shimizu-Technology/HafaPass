# frozen_string_literal: true

require "time"

class EmailRateSlot < ApplicationRecord
  DEFAULT_SLOT = "resend"
  BACKOFF_SLOT = "resend_backoff"
  DISPATCH_GAP_SLOT = "resend_bulk_dispatch"
  DEFAULT_BACKOFF_SECONDS = 30.0
  # Caps HåfaPass's own fallback backoff. Provider-supplied Retry-After or
  # ratelimit-reset timing is honored as given up to MAX_PROVIDER_BACKOFF_SECONDS.
  # A longer provider wait is clamped to that ceiling so a malformed header
  # cannot park the bulk lane for hours; if the provider is still limiting when
  # the cooldown ends, the next 429 starts a new cooldown. Solid Queue workers
  # defer instead of sleeping through a long cooldown inline (MessageDeliveryJob
  # MAX_INLINE_PACE_WAIT / MAX_INLINE_MARKETING_WAIT); non-Solid-Queue adapters
  # still defer bulk marketing waits past MAX_INLINE_MARKETING_WAIT, dispatch-gap
  # waits near the send lease, and repeatedly moving cooldowns.
  MAX_BACKOFF_SECONDS = 300.0
  MAX_PROVIDER_BACKOFF_SECONDS = 3600.0
  MIN_BACKOFF_SECONDS = 1.0

  # Reserve future starts atomically, then release the row before waiting or I/O.
  # Only the dedicated bulk worker uses this lane; priority mail bypasses it.
  def self.dispatch!(name: DEFAULT_SLOT, spacing: nil)
    # Always sleep (even for zero) so the marketing lane keeps one pause point
    # outside any transaction per provider request.
    sleep(reserve!(name: name, spacing: spacing))
    yield
  end

  # Marketing-lane variant of dispatch! for a job that can defer. Returns nil
  # after sleeping for its reserved start, or the time to resume when the wait
  # (a 429 cooldown or a deep backlog) exceeds max_wait. The cheap peek avoids
  # consuming a slot in the common cooldown case.
  def self.dispatch_or_defer!(max_wait:, name: DEFAULT_SLOT, spacing: nil)
    now = Time.current
    blocked_until = [peek_available_at(name: name), peek_backoff_until(name: name)].compact.max
    return blocked_until if blocked_until && blocked_until - now > max_wait.to_f

    wait = reserve!(name: name, spacing: spacing)
    return Time.current + wait if wait > max_wait.to_f

    # Always sleep (even for zero), as in dispatch!.
    sleep(wait)
    nil
  end

  def self.sleep_until!(target_time)
    return 0.0 unless target_time

    wait_seconds = [target_time - Time.current, 0.0].max
    sleep(wait_seconds) if wait_seconds.positive?
    wait_seconds
  end

  def self.reserve!(name: DEFAULT_SLOT, spacing: nil)
    start = reserve_slot_time!(name: name, spacing: spacing)
    [start - Time.current, 0.0].max
  end

  # Reserves the next available paced dispatch timestamp without sleeping.
  # Used by first-send pacing, paced retries, and RuntimeRecoveryJob recovery.
  def self.reserve_slot_time!(name: DEFAULT_SLOT, spacing: nil, min_time: nil)
    slot = create_or_find_by!(name: name) { |row| row.available_at = Time.current }
    slot.with_lock do
      now = Time.current
      start = [slot.available_at, now, min_time].compact.max
      effective_spacing = spacing ? spacing.to_f : default_spacing_seconds
      effective_spacing = effective_spacing.clamp(0.5, 30.0)
      slot.update!(available_at: start + effective_spacing)
      start
    end
  end

  # Claims the next actual dispatch start for the paced bulk lane. Unlike
  # reservations made at enqueue time, this is consumed only when a worker is
  # about to send, so overdue jobs that resume together are still spaced.
  def self.claim_dispatch_start!(spacing:, name: DISPATCH_GAP_SLOT)
    slot = create_or_find_by!(name: name) { |row| row.available_at = Time.current }
    slot.with_lock do
      start = [slot.available_at, Time.current].max
      slot.update!(available_at: start + spacing.to_f.clamp(0.5, 30.0))
      start
    end
  end

  def self.peek_available_at(name: DEFAULT_SLOT)
    where(name: name).pick(:available_at)
  end

  def self.peek_backoff_until(name: DEFAULT_SLOT)
    where(name: backoff_slot_name(name)).pick(:available_at)
  end

  def self.backoff_slot_name(name = DEFAULT_SLOT)
    name == DEFAULT_SLOT ? BACKOFF_SLOT : "#{name}_backoff"
  end

  def self.default_spacing_seconds
    rate = Float(ENV.fetch("EMAIL_REQUESTS_PER_SECOND", "1"), exception: false).to_f.clamp(0.1, 2.0)
    1.0 / rate
  end

  def self.bulk_transactional_spacing_seconds
    [RosterImports::Config.mail_min_spacing_seconds, default_spacing_seconds].max
  end

  # Pushes both the bulk rate slot and the explicit 429 cooldown marker forward
  # on 429 rate-limit responses, honoring provider Retry-After / ratelimit-reset
  # timing when present or applying bounded exponential fallback backoff when omitted.
  def self.backoff!(seconds: nil, name: DEFAULT_SLOT)
    delay = if seconds.present? && seconds.to_f.positive?
      seconds.to_f.clamp(MIN_BACKOFF_SECONDS, MAX_PROVIDER_BACKOFF_SECONDS)
    else
      DEFAULT_BACKOFF_SECONDS
    end
    target = Time.current + delay
    backoff_slot = create_or_find_by!(name: backoff_slot_name(name)) { |row| row.available_at = target }
    backoff_slot.with_lock do
      next_backoff = [backoff_slot.available_at, target].max
      backoff_slot.update!(available_at: next_backoff)
    end
    slot = create_or_find_by!(name: name) { |row| row.available_at = target }
    slot.with_lock do
      next_available = [slot.available_at, target].max
      slot.update!(available_at: next_available)
      next_available
    end
  end

  # Extracts provider retry delay in seconds from a Resend::Error::RateLimitExceededError.
  # Returns nil when the provider supplied no Retry-After or ratelimit-reset timing.
  def self.extract_retry_after_seconds(error, now: Time.current)
    return nil unless error

    if error.respond_to?(:retry_after) && error.retry_after.to_i.positive?
      return error.retry_after.to_i.to_f.clamp(MIN_BACKOFF_SECONDS, MAX_PROVIDER_BACKOFF_SECONDS)
    end

    headers = error.respond_to?(:headers) && error.headers.is_a?(Hash) ? error.headers : {}
    normalized = headers.transform_keys { |k| k.to_s.downcase }

    if (raw_retry = normalized["retry-after"].to_s.strip.presence)
      if raw_retry.match?(/\A\d+(?:\.\d+)?\z/)
        val = raw_retry.to_f
        return val.clamp(MIN_BACKOFF_SECONDS, MAX_PROVIDER_BACKOFF_SECONDS) if val.positive?
      else
        begin
          parsed = Time.httpdate(raw_retry)
          delta = parsed - now
          return delta.clamp(MIN_BACKOFF_SECONDS, MAX_PROVIDER_BACKOFF_SECONDS) if delta.positive?
        rescue ArgumentError
          nil
        end
      end
    end

    raw_reset = if error.respond_to?(:rate_limit_reset) && error.rate_limit_reset.to_i.positive?
      error.rate_limit_reset.to_i
    elsif normalized["ratelimit-reset"].to_s.strip.match?(/\A\d+\z/)
      normalized["ratelimit-reset"].to_i
    end
    if raw_reset&.positive?
      delta = raw_reset > (now.to_i - 60) ? (raw_reset - now.to_i) : raw_reset
      return delta.to_f.clamp(MIN_BACKOFF_SECONDS, MAX_PROVIDER_BACKOFF_SECONDS) if delta.positive?
    end

    nil
  end

  def self.fallback_rate_limit_backoff_seconds(executions: 1)
    step = [executions.to_i, 1].max
    (DEFAULT_BACKOFF_SECONDS * (2**(step - 1))).clamp(DEFAULT_BACKOFF_SECONDS, MAX_BACKOFF_SECONDS)
  end
end

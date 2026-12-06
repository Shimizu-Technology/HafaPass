# frozen_string_literal: true

require "time"

class EmailRateSlot < ApplicationRecord
  DEFAULT_SLOT = "resend"
  DEFAULT_BACKOFF_SECONDS = 30.0
  MAX_BACKOFF_SECONDS = 300.0
  MIN_BACKOFF_SECONDS = 1.0

  # Reserve future starts atomically, then release the row before waiting or I/O.
  # Only the dedicated bulk worker uses this lane; priority mail bypasses it.
  def self.dispatch!(name: DEFAULT_SLOT, spacing: nil)
    wait_seconds = reserve!(name: name, spacing: spacing)
    sleep(wait_seconds) if wait_seconds.positive?
    yield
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

  def self.peek_available_at(name: DEFAULT_SLOT)
    where(name: name).pick(:available_at)
  end

  def self.default_spacing_seconds
    rate = Float(ENV.fetch("EMAIL_REQUESTS_PER_SECOND", "1"), exception: false).to_f.clamp(0.1, 2.0)
    1.0 / rate
  end

  def self.bulk_transactional_spacing_seconds
    [RosterImports::Config.mail_min_spacing_seconds, default_spacing_seconds].max
  end

  # Pushes the bulk rate slot forward on 429 rate-limit responses, honoring
  # provider Retry-After / ratelimit-reset timing when present or applying
  # bounded exponential fallback backoff when omitted.
  def self.backoff!(seconds: nil, name: DEFAULT_SLOT)
    delay = if seconds.present? && seconds.to_f.positive?
      seconds.to_f.clamp(MIN_BACKOFF_SECONDS, MAX_BACKOFF_SECONDS)
    else
      DEFAULT_BACKOFF_SECONDS
    end
    target = Time.current + delay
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
      return error.retry_after.to_i.to_f.clamp(MIN_BACKOFF_SECONDS, MAX_BACKOFF_SECONDS)
    end

    headers = error.respond_to?(:headers) && error.headers.is_a?(Hash) ? error.headers : {}
    normalized = headers.transform_keys { |k| k.to_s.downcase }

    if (raw_retry = normalized["retry-after"].to_s.strip.presence)
      if raw_retry.match?(/\A\d+(?:\.\d+)?\z/)
        val = raw_retry.to_f
        return val.clamp(MIN_BACKOFF_SECONDS, MAX_BACKOFF_SECONDS) if val.positive?
      else
        begin
          parsed = Time.httpdate(raw_retry)
          delta = parsed - now
          return delta.clamp(MIN_BACKOFF_SECONDS, MAX_BACKOFF_SECONDS) if delta.positive?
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
      return delta.to_f.clamp(MIN_BACKOFF_SECONDS, MAX_BACKOFF_SECONDS) if delta.positive?
    end

    nil
  end

  def self.fallback_rate_limit_backoff_seconds(executions: 1)
    step = [executions.to_i, 1].max
    (DEFAULT_BACKOFF_SECONDS * (2**(step - 1))).clamp(DEFAULT_BACKOFF_SECONDS, MAX_BACKOFF_SECONDS)
  end
end

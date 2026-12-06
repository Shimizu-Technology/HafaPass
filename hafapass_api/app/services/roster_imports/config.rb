# frozen_string_literal: true

require "digest"

module RosterImports
  module Config
    class MissingSecretError < StandardError; end
    class FeatureDisabledError < StandardError; end

    INTAKE_ENV_FLAG = "ROSTER_IMPORT_INTAKE_ENABLED"
    ISSUANCE_ENV_FLAG = "ROSTER_IMPORT_ISSUANCE_ENABLED"
    MAIL_RELEASE_ENV_FLAG = "ROSTER_IMPORT_MAIL_RELEASE_ENABLED"
    PURGE_ENV_FLAG = "ROSTER_IMPORT_PURGE_ENABLED"
    ALIAS_SECRET_ENV = "ROSTER_ALIAS_HMAC_SECRET"
    MAIL_MIN_SPACING_ENV = "ROSTER_MAIL_MIN_SPACING_SECONDS"
    MAIL_DAILY_QUOTA_ENV = "ROSTER_MAIL_DAILY_QUOTA"
    DEFAULT_MAIL_MIN_SPACING_SECONDS = 1.0
    MIN_MAIL_SPACING_SECONDS = 0.5
    MAX_MAIL_SPACING_SECONDS = 30.0
    DEFAULT_MAIL_DAILY_QUOTA = 1_500
    MIN_SECRET_BYTES = 32

    # Raw upload and staging deadlines:
    # - 72 hours for draft/preview staging, capped at event end when sooner
    # - 1 hour ceiling for orphaned request temp spool directories (reaped every
    #   10 minutes after a conservative 45-minute inactivity window so worst-case
    #   reap latency stays <= 55 minutes without touching active uploads)
    # - 14 days after event end for preview metadata. Final participant records
    #   follow the ticket-class retention schedule (7 years after year end, then anonymize).
    DRAFT_TTL = 72.hours
    ORPHAN_TEMP_CEILING = 1.hour
    ORPHAN_TEMP_MAX_AGE = 45.minutes
    ROSTER_DEADLINE_AFTER_EVENT = 14.days
    COMMIT_RUN_MAX_LIFETIME = 7.days
    COMMIT_LEASE_DURATION = 2.minutes
    MANUAL_LEASE_DURATION = 1.minute

    MAX_FILE_BYTES = 5 * 1024 * 1024 # 5 MiB
    MAX_MULTIPART_BODY_BYTES = MAX_FILE_BYTES + 512 * 1024 # 5 MiB CSV + multipart/mapping overhead
    MAX_DATA_ROWS = 5_000
    MAX_COLUMNS = 60
    MAX_NAME_LENGTH = 160
    MAX_EMAIL_LENGTH = 254
    MAX_ACADEMY_LENGTH = 160
    MAX_DIVISION_LENGTH = 160
    ROSTER_PLACEHOLDER_DOMAIN = "@hafapass.invalid"

    class << self
      # Default OFF in production and staging; explicitly enabled via ROSTER_IMPORT_INTAKE_ENABLED=true.
      # Enabled in local development/test unless explicitly set to "false".
      def intake_enabled?(env: ENV, environment: Rails.env)
        raw = env[INTAKE_ENV_FLAG]
        if %w[production staging].include?(environment.to_s)
          raw == "true"
        else
          raw != "false"
        end
      end

      # Default OFF in production and staging; explicitly enabled via ROSTER_IMPORT_ISSUANCE_ENABLED=true.
      # Enabled in local development/test unless explicitly set to "false".
      def issuance_enabled?(env: ENV, environment: Rails.env)
        raw = env[ISSUANCE_ENV_FLAG]
        if %w[production staging].include?(environment.to_s)
          raw == "true"
        else
          raw != "false"
        end
      end

      def roster_placeholder_email
        "no-email-roster-#{SecureRandom.hex(8)}#{ROSTER_PLACEHOLDER_DOMAIN}"
      end

      def issuance_cutoff_at(event:, config: nil)
        [config&.issuance_cutoff_at, event_end_anchor(event)].compact.min
      end

      # Strictly OFF by default in every environment; live roster mail release
      # requires explicit ROSTER_IMPORT_MAIL_RELEASE_ENABLED=true.
      def mail_release_enabled?(env: ENV)
        env[MAIL_RELEASE_ENV_FLAG] == "true"
      end

      def mail_min_spacing_seconds(env: ENV)
        raw = Float(env[MAIL_MIN_SPACING_ENV].to_s.strip, exception: false)
        return DEFAULT_MAIL_MIN_SPACING_SECONDS if raw.nil? || !raw.finite?

        raw.clamp(MIN_MAIL_SPACING_SECONDS, MAX_MAIL_SPACING_SECONDS)
      end

      def mail_daily_quota_limit(env: ENV)
        raw = Integer(env[MAIL_DAILY_QUOTA_ENV].to_s.strip, 10, exception: false)
        return DEFAULT_MAIL_DAILY_QUOTA if raw.nil? || raw <= 0

        raw
      end

      def mail_expired?(event:, at: Time.current)
        anchor = event_end_anchor(event)
        anchor.present? && at >= anchor
      end

      # Default OFF everywhere (dry-run by default). Independent of DataRetention.destructive_enabled?.
      def purge_enabled?(env: ENV)
        env[PURGE_ENV_FLAG] == "true"
      end

      def alias_secret_configured?(env: ENV, environment: Rails.env)
        raw = env[ALIAS_SECRET_ENV].to_s.strip
        return raw.bytesize >= MIN_SECRET_BYTES if %w[production staging].include?(environment.to_s)

        raw.blank? || raw.bytesize >= MIN_SECRET_BYTES
      end

      # Not required at boot when features are off. Fails closed when intake/digesting runs in prod/staging.
      def alias_secret!(env: ENV, environment: Rails.env)
        raw = env[ALIAS_SECRET_ENV].to_s.strip
        if raw.present?
          if raw.bytesize < MIN_SECRET_BYTES
            raise MissingSecretError, "#{ALIAS_SECRET_ENV} must be at least #{MIN_SECRET_BYTES} bytes"
          end

          return raw
        end

        if %w[production staging].include?(environment.to_s)
          raise MissingSecretError, "#{ALIAS_SECRET_ENV} must be configured (at least #{MIN_SECRET_BYTES} bytes) when roster intake is enabled"
        end

        Digest::SHA256.hexdigest("hafapass-local-only-roster-alias-hmac-secret")
      end

      def encryption_configured?
        cfg = Rails.application.config.active_record.encryption
        cfg.primary_key.present? && cfg.deterministic_key.present? && cfg.key_derivation_salt.present?
      end

      def draft_expires_at(event:, at: Time.current)
        candidate = at + DRAFT_TTL
        event_end = event_end_anchor(event)
        return candidate if event_end.nil?

        [candidate, event_end].min
      end

      def roster_deadline_at(event:, at: Time.current)
        anchor = event_end_anchor(event) || at
        anchor + ROSTER_DEADLINE_AFTER_EVENT
      end

      def event_end_anchor(event)
        return nil unless event

        if event.ends_at.present?
          return event.respond_to?(:effective_ends_at) ? (event.effective_ends_at || event.ends_at) : event.ends_at
        end

        if event.respond_to?(:pass_only_event?) && event.pass_only_event?
          return event.respond_to?(:effective_ends_at) ? (event.effective_ends_at || event.starts_at) : event.starts_at
        end

        effective = event.respond_to?(:effective_ends_at) ? event.effective_ends_at : nil
        door_window_close = event.respond_to?(:admit_now_window) ? event.admit_now_window&.dig(:closes_at) : nil
        fallback_end = door_window_close || (event.starts_at ? event.starts_at + Event::ADMIT_NOW_DEFAULT_DURATION : nil)
        [effective, fallback_end].compact.max
      end
    end
  end
end

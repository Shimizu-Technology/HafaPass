# frozen_string_literal: true

# Reads the serving process's effective translation rollout posture from ENV
# without exposing credentials, event IDs (in public payloads), or malformed
# raw environment values.
module TranslationRolloutStatus
  SUPPORTED_LOCALES = %w[en ko ja zh-Hant zh tl pt].freeze
  TARGET_LOCALES = (SUPPORTED_LOCALES - ["en"]).freeze
  ROLLOUT_ID_PATTERN = /\A[A-Za-z0-9._:@\/-]{1,128}\z/
  POSITIVE_INTEGER_PATTERN = /\A[1-9]\d*\z/

  module_function

  def revision
    ApplicationRevision.configured? ? ApplicationRevision.current.downcase : nil
  end

  def enabled_locales(env: ENV)
    return SUPPORTED_LOCALES & AppLocale.enabled if env.equal?(ENV)

    configured = env.fetch("HAFAPASS_ENABLED_LOCALES", AppLocale::DEFAULT)
      .to_s
      .split(",")
      .filter_map { |code| AppLocale.normalize(code) }
    SUPPORTED_LOCALES & ([AppLocale::DEFAULT] + configured)
  end

  def preview_locales(env: ENV)
    configured = env.fetch("HAFAPASS_LOCALE_PREVIEW_LOCALES", "")
      .to_s
      .split(",")
      .filter_map { |code| AppLocale.normalize(code) }
    TARGET_LOCALES & configured
  end

  def machine_translation?(env: ENV)
    return AppLocale.machine_translation_enabled? if env.equal?(ENV)

    ActiveModel::Type::Boolean.new.cast(env.fetch("HAFAPASS_MACHINE_TRANSLATION", "false")) == true
  end

  # T4 reporting/gate contract aligned with T1 (#338)'s GtTranslationService.event_allowed?
  # runtime enforcement (not enforced at runtime until T1 lands):
  # blank env reports "all" (all eligible events); non-blank env reports "allowlist"
  # with the exact stripped non-blank tokens.
  def machine_translation_allowlist_tokens(env: ENV)
    env.fetch("HAFAPASS_MACHINE_TRANSLATION_EVENT_IDS", "")
      .to_s
      .split(",")
      .map(&:strip)
      .reject(&:empty?)
      .uniq
      .sort_by { |token| POSITIVE_INTEGER_PATTERN.match?(token) ? [0, token.to_i, token] : [1, 0, token] }
  end

  def machine_translation_allowlist_scope(env: ENV)
    machine_translation_allowlist_tokens(env: env).empty? ? "all" : "allowlist"
  end

  def machine_translation_allowlist_event_ids(env: ENV)
    machine_translation_allowlist_tokens(env: env)
  end

  def machine_translation_allowlist_invalid_count(env: ENV)
    machine_translation_allowlist_tokens(env: env).count { |token| !POSITIVE_INTEGER_PATTERN.match?(token) }
  end

  def rollout_id(env: ENV)
    raw = env["HAFAPASS_ROLLOUT_ID"].to_s.strip
    ROLLOUT_ID_PATTERN.match?(raw) ? raw : nil
  end

  # Public health posture: never exposes event IDs, credentials, or raw env text.
  def public_payload(env: ENV)
    tokens = machine_translation_allowlist_tokens(env: env)
    {
      enabled_locales: enabled_locales(env: env),
      preview_locales: preview_locales(env: env),
      machine_translation: machine_translation?(env: env),
      machine_translation_allowlist_count: tokens.length,
      rollout_id: rollout_id(env: env)
    }
  end

  # Operator-only posture for authenticated platform admins.
  def operator_payload(env: ENV)
    tokens = machine_translation_allowlist_tokens(env: env)
    invalid_count = tokens.count { |token| !POSITIVE_INTEGER_PATTERN.match?(token) }
    {
      revision: revision,
      enabled_locales: enabled_locales(env: env),
      preview_locales: preview_locales(env: env),
      machine_translation: machine_translation?(env: env),
      machine_translation_allowlist_scope: tokens.empty? ? "all" : "allowlist",
      machine_translation_allowlist_event_ids: tokens,
      machine_translation_allowlist_count: tokens.length,
      machine_translation_allowlist_invalid_count: invalid_count,
      rollout_id: rollout_id(env: env)
    }
  end
end

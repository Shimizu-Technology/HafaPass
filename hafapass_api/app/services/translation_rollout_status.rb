# frozen_string_literal: true

# Reads the serving process's effective translation rollout posture from ENV
# without exposing credentials, event IDs (in public payloads), or malformed
# raw environment values.
module TranslationRolloutStatus
  ROLLOUT_ID_PATTERN = /\A[A-Za-z0-9._:@\/-]{1,128}\z/
  POSITIVE_INTEGER_PATTERN = /\A[1-9]\d*\z/

  module_function

  def revision
    ApplicationRevision.configured? ? ApplicationRevision.current.downcase : nil
  end

  def enabled_locales(env: ENV)
    return AppLocale.enabled if env.equal?(ENV)

    configured = env.fetch("HAFAPASS_ENABLED_LOCALES", AppLocale::DEFAULT)
      .to_s
      .split(",")
      .filter_map { |code| AppLocale.normalize(code) }
    AppLocale::SUPPORTED & ([AppLocale::DEFAULT] + configured)
  end

  def preview_locales(env: ENV)
    configured = env.fetch("HAFAPASS_PREVIEW_LOCALES", "")
      .to_s
      .split(",")
      .filter_map { |code| AppLocale.normalize(code) }
    AppLocale::TRANSLATION_TARGETS & configured
  end

  def machine_translation?(env: ENV)
    return AppLocale.machine_translation_enabled? if env.equal?(ENV)

    ActiveModel::Type::Boolean.new.cast(env.fetch("HAFAPASS_MACHINE_TRANSLATION", "false")) == true
  end

  def machine_translation_allowlist_event_ids(env: ENV)
    env.fetch("HAFAPASS_MACHINE_TRANSLATION_EVENT_IDS", "")
      .to_s
      .split(",")
      .map(&:strip)
      .select { |value| POSITIVE_INTEGER_PATTERN.match?(value) }
      .map(&:to_i)
      .uniq
      .sort
  end

  def rollout_id(env: ENV)
    raw = env["HAFAPASS_ROLLOUT_ID"].to_s.strip
    ROLLOUT_ID_PATTERN.match?(raw) ? raw : nil
  end

  # Public health posture: never exposes event IDs, credentials, or raw env text.
  def public_payload(env: ENV)
    ids = machine_translation_allowlist_event_ids(env: env)
    {
      enabled_locales: enabled_locales(env: env),
      preview_locales: preview_locales(env: env),
      machine_translation: machine_translation?(env: env),
      machine_translation_allowlist_count: ids.length,
      rollout_id: rollout_id(env: env)
    }
  end

  # Operator-only posture for authenticated platform admins.
  def operator_payload(env: ENV)
    ids = machine_translation_allowlist_event_ids(env: env)
    {
      revision: revision,
      enabled_locales: enabled_locales(env: env),
      preview_locales: preview_locales(env: env),
      machine_translation: machine_translation?(env: env),
      machine_translation_allowlist_event_ids: ids,
      machine_translation_allowlist_count: ids.length,
      rollout_id: rollout_id(env: env)
    }
  end
end

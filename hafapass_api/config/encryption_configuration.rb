# frozen_string_literal: true

require "digest"

module EncryptionConfiguration
  ENCRYPTED_DELIVERY_WRITES_ENV = "HAFAPASS_ENCRYPTED_DELIVERY_WRITES"
  TRUTHY_FLAG_VALUES = %w[1 true yes on].freeze
  KEY_SUFFIXES = %w[PRIMARY_KEY DETERMINISTIC_KEY KEY_DERIVATION_SALT].freeze
  REQUIRED_ENV_KEYS = KEY_SUFFIXES.map { |suffix| "ACTIVE_RECORD_ENCRYPTION_#{suffix}" }.freeze
  LOCAL_FALLBACK_VALUES = KEY_SUFFIXES.map { |suffix| Digest::SHA256.hexdigest("hafapass-local-only-#{suffix}") }.freeze

  def self.encrypted_delivery_writes_enabled?(env: ENV)
    TRUTHY_FLAG_VALUES.include?(env[ENCRYPTED_DELIVERY_WRITES_ENV].to_s.strip.downcase)
  end

  def self.keys(environment:, env: ENV)
    # Staging may run without tax collection configured. Do not substitute
    # predictable keys there; an attempted encrypted write must fail closed.
    return nil if environment.to_s == "staging" && REQUIRED_ENV_KEYS.any? { |name| env[name].blank? }

    KEY_SUFFIXES.to_h do |suffix|
      name = "ACTIVE_RECORD_ENCRYPTION_#{suffix}"
      value = env[name].presence
      if value.nil?
        raise "#{name} is required" unless %w[development test].include?(environment.to_s)

        value = Digest::SHA256.hexdigest("hafapass-local-only-#{suffix}")
      end
      [suffix.downcase, value]
    end
  end

  def self.configured_in_env?(env: ENV)
    REQUIRED_ENV_KEYS.all? do |name|
      value = env[name].to_s
      value.present? && value == value.strip && !LOCAL_FALLBACK_VALUES.include?(value)
    end
  end

  def self.usable?(env: ENV, environment: Rails.env)
    unless %w[development test].include?(environment.to_s)
      return false unless configured_in_env?(env: env)
    end

    config = ActiveRecord::Encryption.config
    return false if config.primary_key.blank? || config.deterministic_key.blank? || config.key_derivation_salt.blank?

    encryptor = ActiveRecord::Encryption.encryptor
    probe = "hafapass-encryption-readiness-probe"
    ciphertext = encryptor.encrypt(probe)
    ciphertext.is_a?(String) && ciphertext != probe && encryptor.decrypt(ciphertext) == probe
  rescue StandardError
    false
  end
end

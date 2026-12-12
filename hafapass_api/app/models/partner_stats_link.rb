# frozen_string_literal: true

require "base64"
require "digest"
require "openssl"
require "securerandom"

class PartnerStatsLink < ApplicationRecord
  class MissingSecretError < StandardError; end

  MIN_SECRET_BYTES = 32
  TOKEN_PURPOSE = "partner_stats_link_v1"

  belongs_to :promoter
  belongs_to :event
  belongs_to :created_by_user, class_name: "User", optional: true
  belongs_to :revoked_by_user, class_name: "User", optional: true

  before_validation :assign_token_material, on: :create

  validates :token_digest, presence: true, uniqueness: true, length: { is: 64 }
  validates :salt, presence: true, length: { maximum: 64 }
  validates :key_version, numericality: { only_integer: true, greater_than: 0 }
  validates :expires_at, presence: true

  scope :active, ->(at = Time.current) { where(revoked_at: nil).where("expires_at > ?", at) }

  class << self
    def digest_token(raw_token)
      Digest::SHA256.hexdigest(raw_token.to_s)
    end

    def find_by_raw_token(raw_token)
      value = raw_token.to_s.strip
      return nil if value.blank?

      digest = digest_token(value)
      link = find_by(token_digest: digest)
      return nil unless link && ActiveSupport::SecurityUtils.secure_compare(link.token_digest, digest)

      link
    end

    def current_key_version
      raw = ENV["PARTNER_STATS_LINK_SECRET_VERSION"].to_s.strip
      return 1 if raw.blank?

      version = Integer(raw, exception: false)
      raise MissingSecretError, "PARTNER_STATS_LINK_SECRET_VERSION must be a positive integer" unless version&.positive?

      version
    end

    def signing_key(version = current_key_version)
      ver = Integer(version, exception: false)
      raise MissingSecretError, "Invalid partner stats link key version" unless ver&.positive?

      secret = secret_for_version(ver)
      if secret.present? && secret.bytesize >= MIN_SECRET_BYTES
        OpenSSL::HMAC.digest("SHA256", secret, "#{TOKEN_PURPOSE}:v#{ver}")
      elsif Rails.env.development? || Rails.env.test?
        Rails.application.key_generator.generate_key("#{TOKEN_PURPOSE}:v#{ver}", 32)
      else
        raise MissingSecretError,
          "PARTNER_STATS_LINK_SECRET#{ver == 1 ? '' : "_V#{ver}"} must be configured (at least #{MIN_SECRET_BYTES} bytes)"
      end
    end

    def configured?
      return true if Rails.env.development? || Rails.env.test?

      secret_for_version(current_key_version).to_s.bytesize >= MIN_SECRET_BYTES
    rescue MissingSecretError
      false
    end

    private

    def secret_for_version(version)
      env_val = ENV["PARTNER_STATS_LINK_SECRET_V#{version}"].to_s.strip.presence
      env_val ||= ENV["PARTNER_STATS_LINK_SECRET"].to_s.strip.presence if version == 1
      return env_val if env_val.present?

      creds = Rails.application.credentials
      cred_val = creds.dig(:partner_stats_link_secrets, :"v#{version}").to_s.strip.presence
      cred_val ||= creds.dig(:partner_stats_link_secret).to_s.strip.presence if version == 1
      cred_val
    end
  end

  def raw_token
    raise "Cannot derive token without promoter_id and salt" if promoter_id.blank? || salt.blank?

    message = "partner-stats:v#{key_version}:p#{promoter_id}:e#{event_id}:#{salt}"
    Base64.urlsafe_encode64(OpenSSL::HMAC.digest("SHA256", self.class.signing_key(key_version), message), padding: false)
  end

  def active?(at: Time.current)
    revoked_at.nil? && expires_at > at
  end

  def expired?(at: Time.current)
    expires_at.present? && expires_at <= at
  end

  def revoked?
    revoked_at.present?
  end

  def revoke!(user:, at: Time.current)
    return self if revoked_at.present?

    update!(revoked_at: at, revoked_by_user: user)
    self
  end

  private

  def assign_token_material
    self.salt ||= SecureRandom.hex(16)
    self.key_version = self.class.current_key_version unless will_save_change_to_key_version?
    self.expires_at ||= default_expires_at
    self.token_digest = self.class.digest_token(raw_token) if promoter_id.present? && event_id.present?
  end

  def default_expires_at
    event&.effective_ends_at&.+(90.days) || 90.days.from_now
  end
end

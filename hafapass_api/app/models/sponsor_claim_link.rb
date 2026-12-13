# frozen_string_literal: true

class SponsorClaimLink < ApplicationRecord
  TOKEN_PURPOSE = "sponsor-claim"
  MIN_SECRET_BYTES = 32
  MAX_SECRET_VERSION = 2_147_483_647

  class MissingSecretError < StandardError; end
  class TokenVerificationError < StandardError; end

  belongs_to :sponsor_package
  belongs_to :created_by_user, class_name: "User", optional: true
  has_many :sponsor_claims, dependent: :restrict_with_error

  validates :token_digest, presence: true, uniqueness: true, length: { is: 64 }
  validates :token_salt, presence: true, length: { is: 64 }
  validates :secret_version, presence: true,
    numericality: { only_integer: true, greater_than: 0, less_than_or_equal_to: MAX_SECRET_VERSION }
  validates :generation, presence: true, numericality: { only_integer: true, greater_than: 0 }
  validates :expires_at, presence: true

  scope :active, -> { where(revoked_at: nil) }

  class << self
    def current_secret_version
      raw = ENV["SPONSOR_CLAIM_LINK_SECRET_VERSION"].to_s.strip
      return 1 if raw.blank?

      version = Integer(raw, exception: false)
      unless version&.between?(1, MAX_SECRET_VERSION)
        raise MissingSecretError, "SPONSOR_CLAIM_LINK_SECRET_VERSION must be an integer between 1 and #{MAX_SECRET_VERSION}"
      end

      version
    end

    def signing_key(version = current_secret_version)
      ver = Integer(version, exception: false)
      raise MissingSecretError, "Invalid sponsor claim link secret version" unless ver&.between?(1, MAX_SECRET_VERSION)

      secret = secret_for_version(ver)
      if secret.present? && secret.bytesize >= MIN_SECRET_BYTES
        OpenSSL::HMAC.digest("SHA256", secret, "#{TOKEN_PURPOSE}:v#{ver}")
      elsif Rails.env.development? || Rails.env.test?
        Rails.application.key_generator.generate_key("#{TOKEN_PURPOSE}:v#{ver}", 32)
      else
        raise MissingSecretError,
          "SPONSOR_CLAIM_LINK_SECRET#{ver == 1 ? '' : "_V#{ver}"} must be configured (at least #{MIN_SECRET_BYTES} bytes)"
      end
    end

    def configured?
      return true if Rails.env.development? || Rails.env.test?

      secret_for_version(current_secret_version).to_s.bytesize >= MIN_SECRET_BYTES
    rescue MissingSecretError
      false
    end

    def digest_token(raw_token)
      Digest::SHA256.hexdigest(raw_token)
    end

    def find_by_token(raw_token)
      return nil unless raw_token.is_a?(String) && raw_token.present? && !raw_token.match?(/[[:cntrl:]]/)

      digest = digest_token(raw_token)
      link = find_by(token_digest: digest)
      return nil unless link && ActiveSupport::SecurityUtils.secure_compare(link.token_digest, digest)

      link
    end

    private

    def secret_for_version(version)
      env_val = ENV["SPONSOR_CLAIM_LINK_SECRET_V#{version}"].to_s.strip.presence
      env_val ||= ENV["SPONSOR_CLAIM_LINK_SECRET"].to_s.strip.presence if version == 1
      return env_val if env_val.present?

      creds = Rails.application.credentials
      cred_val = creds.dig(:sponsor_claim_link_secrets, :"v#{version}").to_s.strip.presence
      cred_val ||= creds.dig(:sponsor_claim_link_secret).to_s.strip.presence if version == 1
      cred_val
    end
  end

  def raw_token
    raise "Cannot derive token without sponsor_package_id and token_salt" if sponsor_package_id.blank? || token_salt.blank?

    message = "#{TOKEN_PURPOSE}:v#{secret_version}:p#{sponsor_package_id}:g#{generation}:#{token_salt}"
    OpenSSL::HMAC.hexdigest("SHA256", self.class.signing_key(secret_version), message)
  end

  def active?
    revoked_at.nil?
  end

  def expired?(at: Time.current)
    expires_at <= at
  end

  def usable?(at: Time.current)
    active? && !expired?(at: at)
  end

  # When rotating SPONSOR_CLAIM_LINK_SECRET_VERSION, retain previous
  # SPONSOR_CLAIM_LINK_SECRET_V<n> keys while existing links still need reveal.
  def claim_url
    token = raw_token
    if token_digest.present?
      derived_digest = self.class.digest_token(token)
      unless ActiveSupport::SecurityUtils.secure_compare(token_digest, derived_digest)
        raise TokenVerificationError,
          "Derived sponsor claim token does not match saved digest for secret version #{secret_version}"
      end
    end
    "#{PublicSiteUrl.frontend}/claim#token=#{token}"
  end

  def revoke!(at: Time.current)
    update!(revoked_at: at)
  end

  before_validation :set_token_fields, on: :create

  private

  def set_token_fields
    self.token_salt ||= SecureRandom.hex(32)
    self.secret_version ||= self.class.current_secret_version
    return unless sponsor_package_id.present? && token_salt.present?
    return unless secret_version.is_a?(Integer) && secret_version.between?(1, MAX_SECRET_VERSION)

    self.token_digest = self.class.digest_token(raw_token)
  end
end

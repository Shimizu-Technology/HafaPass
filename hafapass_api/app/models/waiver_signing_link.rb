# frozen_string_literal: true

require "base64"
require "digest"
require "openssl"
require "securerandom"

class WaiverSigningLink < ApplicationRecord
  class MissingSecretError < StandardError; end

  MIN_SECRET_BYTES = 32

  MAX_POST_EVENT_WINDOW = 3.days
  FALLBACK_EVENT_DURATION = 12.hours
  RESEND_COOLDOWN = 2.minutes
  TOKEN_PURPOSE = "waiver_signing_link_v1"

  belongs_to :ticket
  belongs_to :order
  belongs_to :event
  has_many :waiver_acceptances, dependent: :restrict_with_error

  before_validation :normalize_recipient
  before_validation :assign_token_material, on: :create

  validates :token_digest, presence: true, uniqueness: true, length: { is: 64 }
  validates :token_salt, presence: true
  validates :token_version, numericality: { only_integer: true, greater_than_or_equal_to: 1 }
  validates :holder_generation, numericality: { only_integer: true, greater_than_or_equal_to: 0 }
  validates :pass_admission_number, numericality: { only_integer: true, greater_than_or_equal_to: 1 }
  validates :recipient_email, presence: true, format: { with: URI::MailTo::EMAIL_REGEXP }
  validates :participant_name, length: { maximum: 120 }, allow_blank: true
  validates :expires_at, presence: true
  validate :associations_match

  scope :active_links, ->(at = Time.current) { where(used_at: nil, revoked_at: nil).where("expires_at > ?", at) }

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

    def default_expires_at_for(event, now: Time.current)
      base = if event&.ends_at.present?
        event.ends_at
      elsif event&.starts_at.present?
        event.starts_at + FALLBACK_EVENT_DURATION
      else
        now + 7.days
      end
      [base + MAX_POST_EVENT_WINDOW, now + 24.hours].max
    end

    def current_token_version
      raw = ENV["WAIVER_LINK_SECRET_VERSION"].to_s.strip
      return 1 if raw.blank?

      version = Integer(raw, exception: false)
      raise MissingSecretError, "WAIVER_LINK_SECRET_VERSION must be a positive integer" unless version&.positive?

      version
    end

    # Dedicated, versioned secret so rotating SECRET_KEY_BASE never breaks
    # outstanding sign-later links. Set WAIVER_LINK_SECRET (v1) and
    # WAIVER_LINK_SECRET_V<n> + WAIVER_LINK_SECRET_VERSION=<n> for rotation;
    # dev and test fall back to a derived local key when unset.
    def signing_key(version = current_token_version)
      ver = Integer(version, exception: false)
      raise MissingSecretError, "Invalid waiver link token version" unless ver&.positive?

      secret = secret_for_version(ver)
      if secret.present? && secret.bytesize >= MIN_SECRET_BYTES
        OpenSSL::HMAC.digest("SHA256", secret, "#{TOKEN_PURPOSE}:v#{ver}")
      elsif Rails.env.development? || Rails.env.test?
        Rails.application.key_generator.generate_key("#{TOKEN_PURPOSE}:v#{ver}", 32)
      else
        raise MissingSecretError,
          "WAIVER_LINK_SECRET#{ver == 1 ? '' : "_V#{ver}"} must be configured (at least #{MIN_SECRET_BYTES} bytes)"
      end
    end

    # True when sign-later links can be created: a long enough secret for the
    # current version, or the derived dev/test key. Reads configuration only.
    def configured?
      return true if Rails.env.development? || Rails.env.test?

      secret_for_version(current_token_version).to_s.bytesize >= MIN_SECRET_BYTES
    rescue MissingSecretError
      false
    end

    private

    def secret_for_version(version)
      env_val = ENV["WAIVER_LINK_SECRET_V#{version}"].to_s.strip.presence
      env_val ||= ENV["WAIVER_LINK_SECRET"].to_s.strip.presence if version == 1
      return env_val if env_val.present?

      creds = Rails.application.credentials
      cred_val = creds.dig(:waiver_link_secrets, :"v#{version}").to_s.strip.presence
      cred_val ||= creds.dig(:waiver_link_secret).to_s.strip.presence if version == 1
      cred_val
    end
  end

  # Derived deterministically from the dedicated versioned secret + per-row salt
  # so only token_digest is stored in the database while reminders and resends
  # keep earlier emailed links working across secret rotations until revoked or used.
  def raw_token
    raise "Cannot derive token without ticket_id and token_salt" if ticket_id.blank? || token_salt.blank?

    message = "waiver-link:v#{token_version}:t#{ticket_id}:a#{pass_admission_number}:g#{holder_generation}:#{token_salt}"
    Base64.urlsafe_encode64(OpenSSL::HMAC.digest("SHA256", self.class.signing_key(token_version), message), padding: false)
  end

  def signing_url
    "#{PublicSiteUrl.frontend}/waivers/sign#token=#{ERB::Util.url_encode(raw_token)}"
  end

  def expired?(at: Time.current)
    expires_at.present? && expires_at <= at
  end

  def active?(at: Time.current)
    used_at.nil? && revoked_at.nil? && !expired?(at: at)
  end

  def resend_cooldown_active?(at: Time.current)
    last_resent_at.present? && last_resent_at > at - RESEND_COOLDOWN
  end

  def revoke!(at: Time.current)
    return self if revoked_at.present?

    update!(revoked_at: at)
    self
  end

  private

  def normalize_recipient
    self.recipient_email = recipient_email.to_s.strip.downcase
    self.participant_name = participant_name.to_s.squish.presence if participant_name.present?
    self.locale = AppLocale.resolve(param: locale) if new_record? || will_save_change_to_locale?
  end

  def assign_token_material
    self.token_salt ||= SecureRandom.hex(16)
    self.token_version = self.class.current_token_version unless will_save_change_to_token_version?
    self.holder_generation = ticket.waiver_generation if ticket && holder_generation.nil?
    self.expires_at ||= self.class.default_expires_at_for(event || ticket&.event)
    self.token_digest = self.class.digest_token(raw_token) if ticket_id.present?
  end

  def associations_match
    return unless ticket

    errors.add(:order, "must match the ticket order") if order_id != ticket.order_id
    errors.add(:event, "must match the ticket event") if event_id != ticket.event_id
  end
end

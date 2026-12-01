# frozen_string_literal: true

require "base64"
require "digest"
require "openssl"
require "securerandom"

class WaiverSigningLink < ApplicationRecord
  MAX_POST_EVENT_WINDOW = 3.days
  FALLBACK_EVENT_DURATION = 12.hours
  RESEND_COOLDOWN = 2.minutes
  TOKEN_PURPOSE = "waiver_signing_link_v1"

  belongs_to :ticket
  belongs_to :order
  belongs_to :event

  before_validation :normalize_recipient
  before_validation :assign_token_material, on: :create

  validates :token_digest, presence: true, uniqueness: true, length: { is: 64 }
  validates :token_salt, presence: true
  validates :token_version, numericality: { only_integer: true, greater_than_or_equal_to: 1 }
  validates :holder_generation, numericality: { only_integer: true, greater_than_or_equal_to: 0 }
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

    def signing_key
      Rails.application.key_generator.generate_key(TOKEN_PURPOSE, 32)
    end
  end

  # Derived deterministically from the server secret + per-row salt + version so
  # only token_digest is stored in the database while reminders and resends keep
  # earlier emailed links working until revoked or used.
  def raw_token
    raise "Cannot derive token without ticket_id and token_salt" if ticket_id.blank? || token_salt.blank?

    message = "waiver-link:v#{token_version}:t#{ticket_id}:g#{holder_generation}:#{token_salt}"
    Base64.urlsafe_encode64(OpenSSL::HMAC.digest("SHA256", self.class.signing_key, message), padding: false)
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
    self.locale = AppLocale.normalize(locale) || AppLocale::DEFAULT
  end

  def assign_token_material
    self.token_salt ||= SecureRandom.hex(16)
    self.token_version ||= 1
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

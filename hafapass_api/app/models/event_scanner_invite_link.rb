# frozen_string_literal: true

require "digest"
require "securerandom"

class EventScannerInviteLink < ApplicationRecord
  MAX_POST_EVENT_WINDOW = 3.days
  FALLBACK_EVENT_DURATION = 12.hours
  MAX_USES_LIMIT = 500
  MAX_ACTIVE_LINKS_PER_EVENT = 20

  belongs_to :organization
  belongs_to :event
  belongs_to :created_by_user, class_name: "User", optional: true
  belongs_to :revoked_by_user, class_name: "User", optional: true
  has_many :redemptions, class_name: "EventScannerInviteRedemption", dependent: :restrict_with_error
  has_many :joined_users, through: :redemptions, source: :user

  enum :status, { active: 0, revoked: 1 }, prefix: true

  validates :token_digest, presence: true, uniqueness: true, length: { is: 64 }
  validates :label, length: { maximum: 120 }, allow_blank: true
  validates :max_uses, numericality: { only_integer: true, greater_than: 0, less_than_or_equal_to: MAX_USES_LIMIT }, allow_nil: true
  validates :uses_count, numericality: { only_integer: true, greater_than_or_equal_to: 0 }
  validates :expires_at, presence: true
  validate :event_matches_organization
  validate :uses_within_cap
  validate :expires_at_within_event_window, on: :create

  scope :currently_active, ->(at = Time.current) { status_active.where("expires_at > ?", at) }

  class << self
    def generate_raw_token
      SecureRandom.urlsafe_base64(32)
    end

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
      return now + 24.hours if event.nil?

      event.ends_at || (event.starts_at ? event.starts_at + FALLBACK_EVENT_DURATION : now + 24.hours)
    end

    def max_expires_at_for(event, now: Time.current)
      default_expires_at_for(event, now: now) + MAX_POST_EVENT_WINDOW
    end

    def join_url_for(raw_token)
      "#{PublicSiteUrl.frontend}/scanner-invites/join#token=#{ERB::Util.url_encode(raw_token)}"
    end
  end

  def expired?(at: Time.current)
    expires_at.present? && expires_at <= at
  end

  def cap_reached?
    max_uses.present? && uses_count >= max_uses
  end

  def effective?(at: Time.current)
    status_active? && !expired?(at: at) && !cap_reached?
  end

  def state(at: Time.current)
    return "revoked" if status_revoked?
    return "expired" if expired?(at: at)
    return "full" if cap_reached?

    "active"
  end

  private

  def event_matches_organization
    return if event.nil? || organization.nil? || event.organization_id == organization_id

    errors.add(:event, "must belong to the same organization")
  end

  def uses_within_cap
    return if max_uses.nil? || uses_count.nil? || uses_count <= max_uses

    errors.add(:uses_count, "cannot exceed max uses")
  end

  def expires_at_within_event_window
    return if expires_at.blank? || event.nil?

    now = Time.current
    if expires_at <= now
      errors.add(:expires_at, "must be in the future")
      return
    end

    max_allowed = self.class.max_expires_at_for(event, now: now)
    if expires_at > max_allowed
      errors.add(:expires_at, "cannot be more than 3 days after the event ends")
    end
  end
end

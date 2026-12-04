# frozen_string_literal: true

class PrivacyRequest < ApplicationRecord
  KINDS = %w[access deletion].freeze
  STATUSES = %w[submitted verified completed partially_completed blocked].freeze
  GUEST_CHALLENGE_ABANDONED_GRACE = 15.minutes

  belongs_to :user, optional: true
  belongs_to :order, optional: true
  belongs_to :verified_by, class_name: "User", optional: true
  belongs_to :executed_by, class_name: "User", optional: true

  validates :kind, inclusion: { in: KINDS }
  validates :status, inclusion: { in: STATUSES }
  validates :requester_email, presence: true
  validate :subject_present

  def self.normalize_guest_email(email)
    email.to_s.strip.downcase
  end

  def self.valid_guest_email?(email)
    normalized = normalize_guest_email(email)
    normalized.present? && !normalized.end_with?("@privacy.invalid")
  end

  def self.accepted_guest_challenge_delivery?(delivery, privacy_request:, destination:)
    return false unless delivery.is_a?(MessageDelivery)
    return false unless delivery.privacy_request_id == privacy_request.id &&
      delivery.template == "guest_privacy_challenge"
    return false if delivery.privacy_redacted? || delivery.content_replay_blocked?

    accepted_status = delivery.sent? || delivery.delivered? ||
      (delivery.delayed? && delivery.provider_id.present?)
    return false unless accepted_status

    normalized_destination = normalize_guest_email(destination)
    valid_guest_email?(normalized_destination) &&
      normalize_guest_email(delivery.recipient) == normalized_destination
  end

  def verified?
    verified_at.present? && (user_id.present? || guest_challenge_passed_at.present?)
  end

  def abandoned_guest_challenge?(at: Time.current)
    return false unless user_id.nil? && order_id.present?
    return false if verified_at.present? || guest_challenge_passed_at.present? || executed_at.present?
    return false unless %w[submitted blocked].include?(status)

    if MessageDelivery.where(privacy_request_id: id, template: "guest_privacy_challenge")
        .where("send_lease_expires_at > ? OR send_lease_expires_at > ?", Time.current, at).exists?
      return false
    end

    return true if status == "blocked" && guest_challenge_digest.blank?

    if guest_challenge_digest.present?
      active_challenge = guest_challenge_attempts < 5 &&
        guest_challenge_expires_at.present? &&
        guest_challenge_expires_at > at &&
        guest_challenge_expires_at > Time.current
      return !active_challenge
    end

    grace_cutoff = [Time.current, at].min - GUEST_CHALLENGE_ABANDONED_GRACE
    created_at.present? && created_at <= grace_cutoff
  end

  def self.generate_guest_challenge_code
    SecureRandom.random_number(1_000_000).to_s.rjust(6, "0")
  end

  def issue_guest_challenge!(code: self.class.generate_guest_challenge_code, guest_access_version: nil)
    raise ArgumentError, "Only guest requests need an email challenge" if user_id.present?

    attrs = {
      guest_challenge_digest: Digest::SHA256.hexdigest(code),
      guest_challenge_expires_at: 15.minutes.from_now,
      guest_challenge_attempts: 0
    }
    if guest_access_version.present?
      current_result = result.is_a?(Hash) ? result : {}
      attrs[:result] = current_result.merge("guest_access_version" => Integer(guest_access_version))
    end
    update!(attrs)
    code
  end

  def verify_guest_challenge!(code)
    self.class.transaction(requires_new: true) do
      org_id = Order.where(id: order_id).joins(:event).pick("events.organization_id") if order_id.present?
      Organization.where(id: org_id).lock("FOR KEY SHARE").load if org_id
      locked_order = Order.lock("FOR KEY SHARE").find_by(id: order_id) if order_id.present?
      lock!

      return false unless guest_challenge_verifiable_for?(locked_order)

      update!(guest_challenge_attempts: guest_challenge_attempts + 1)
      match = ActiveSupport::SecurityUtils.secure_compare(guest_challenge_digest,
        Digest::SHA256.hexdigest(code.to_s))
      if match
        normalized_email = self.class.normalize_guest_email(requester_email)
        next_result = result.is_a?(Hash) ? result.except("guest_access_version") : {}
        update!(
          status: "verified",
          verified_at: Time.current,
          guest_challenge_digest: nil,
          guest_challenge_expires_at: nil,
          guest_challenge_passed_at: Time.current,
          verified_emails: [normalized_email],
          result: next_result
        )
      end
      match
    end
  end

  private

  def guest_challenge_verifiable_for?(locked_order)
    return false if user_id.present? || status != "submitted" || verified_at.present? ||
      executed_at.present? || retention_anonymized_at.present?
    return false if guest_challenge_digest.blank? || guest_challenge_expires_at.blank? ||
      guest_challenge_expires_at.past? || guest_challenge_attempts >= 5

    normalized_requester = self.class.normalize_guest_email(requester_email)
    return false unless self.class.valid_guest_email?(normalized_requester)
    return false unless locked_order && locked_order.id == order_id
    return false unless locked_order.user_id.nil? && locked_order.retention_anonymized_at.nil? &&
      locked_order.guest_access_revoked_at.nil?
    return false unless self.class.normalize_guest_email(locked_order.buyer_email) == normalized_requester

    recorded_version = result.is_a?(Hash) ? result["guest_access_version"] : nil
    if recorded_version.present?
      return false unless locked_order.guest_access_valid?(version: recorded_version)
    elsif locked_order.guest_access_expires_at.present? && !locked_order.guest_access_expires_at.future?
      return false
    end

    challenge_delivery = MessageDelivery.find_by(privacy_request_id: id, template: "guest_privacy_challenge")
    if challenge_delivery
      return false unless self.class.accepted_guest_challenge_delivery?(
        challenge_delivery,
        privacy_request: self,
        destination: normalized_requester
      )
    end

    true
  end

  def subject_present
    errors.add(:base, "An account or verified guest order is required") unless user_id || order_id
  end
end

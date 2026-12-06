# frozen_string_literal: true

class PrivacyRequest < ApplicationRecord
  KINDS = %w[access deletion].freeze
  STATUSES = %w[submitted verified completed partially_completed blocked].freeze
  GUEST_CHALLENGE_LIFETIME = 15.minutes
  GUEST_CHALLENGE_TEMPLATE = "guest_privacy_challenge"
  GUEST_CHALLENGE_LOCK_TIMEOUT_MS = 2_000
  # Keep all guest-challenge lock waits plus provider HTTP I/O inside a single
  # 19-second request deadline so worst-case waits stay below the 20s client timeout.
  GUEST_CHALLENGE_REQUEST_BUDGET = 19.seconds

  class GuestChallengeLockTimeout < StandardError; end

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
    normalized.present? && !normalized.end_with?(MessageDelivery::PLACEHOLDER_EMAIL_DOMAIN,
      "@privacy.invalid", "@boxoffice.local")
  end

  def self.lock_guest_order(order_id)
    org_id = Order.where(id: order_id).joins(:event).pick("events.organization_id")
    Organization.where(id: org_id).lock("FOR KEY SHARE").load if org_id
    Order.lock("FOR NO KEY UPDATE").find_by(id: order_id)
  end

  def guest_order_request?
    user_id.nil? && order_id.present?
  end

  def guest_challenge_pending?
    guest_order_request? && status == "submitted" && verified_at.nil? && guest_challenge_passed_at.nil? &&
      executed_at.nil? && retention_anonymized_at.nil?
  end

  def self.guest_challenge_lock_timeout_ms
    timeout = Integer(ENV["HAFAPASS_GUEST_CHALLENGE_LOCK_TIMEOUT_MS"], exception: false)
    timeout&.between?(1, 15_000) ? timeout : GUEST_CHALLENGE_LOCK_TIMEOUT_MS
  end

  def self.guest_challenge_request_deadline(now: Process.clock_gettime(Process::CLOCK_MONOTONIC))
    now + GUEST_CHALLENGE_REQUEST_BUDGET.to_f
  end

  def self.remaining_guest_challenge_lock_timeout_ms(request_deadline:, base_timeout_ms: guest_challenge_lock_timeout_ms,
    now: Process.clock_gettime(Process::CLOCK_MONOTONIC))
    return base_timeout_ms if request_deadline.nil?

    remaining_ms = ((request_deadline - now) * 1000.0).floor
    raise GuestChallengeLockTimeout, "Guest privacy challenge request budget exhausted" unless remaining_ms.positive?

    [base_timeout_ms, remaining_ms].min
  end

  # Deletion owns the retention lock and request before acquiring ranked
  # parents. Keep that prefix for every existing guest request mutation that
  # also needs the order. The order lock conflicts with buyer-email updates.
  # Bound the retention-lock wait so unrelated background S3 cleanups cannot
  # exhaust the guest request budget; the transaction rolls back before the
  # timeout error reaches callers.
  def with_guest_challenge_locks(lock_timeout_ms: nil, request_deadline: nil)
    effective_timeout_ms = lock_timeout_ms ||
      self.class.remaining_guest_challenge_lock_timeout_ms(request_deadline: request_deadline)
    LegalHold.with_retention_lock(lock_timeout_ms: effective_timeout_ms) do
      lock!
      yield self.class.lock_guest_order(order_id) if guest_challenge_pending?
    end
  rescue ActiveRecord::LockWaitTimeout
    raise GuestChallengeLockTimeout, "Guest privacy challenge lock acquisition timed out"
  end

  def guest_challenge_eligible_for?(order, credential:, destination:)
    guest_challenge_pending? && guest_challenge_digest.blank? && credential.valid_for?(order) &&
      order.id == order_id && self.class.valid_guest_email?(destination) &&
      self.class.normalize_guest_email(order.buyer_email) == destination &&
      self.class.normalize_guest_email(requester_email) == destination
  end

  def guest_challenge_delivery_key
    "guest-privacy-challenge/#{id}"
  end

  def matches_guest_challenge_delivery?(delivery, destination:)
    delivery.privacy_request_id == id && delivery.channel == "email" && delivery.template == GUEST_CHALLENGE_TEMPLATE &&
      (delivery.order_id.nil? || delivery.order_id == order_id) &&
      self.class.normalize_guest_email(delivery.recipient) == destination
  end

  def accepted_guest_challenge_delivery?(delivery, destination:)
    return false unless delivery && matches_guest_challenge_delivery?(delivery, destination: destination)
    return false if delivery.privacy_redacted? || delivery.content_replay_blocked? || delivery.provider_outcome_unknown?

    if delivery.provider == "resend"
      delivery.provider_id.present? && (delivery.sent? || delivery.delivered? || delivery.delayed?)
    else
      Rails.env.local? && delivery.provider == "simulated" && delivery.sent? && delivery.sent_at.present?
    end
  end

  def lock_guest_challenge_delivery
    guest_challenge_deliveries.lock.find_by(idempotency_key: guest_challenge_delivery_key)
  end

  def live_guest_challenge?(at: Time.current)
    guest_challenge_pending? && guest_challenge_digest.present? && guest_challenge_attempts < 5 &&
      guest_challenge_expires_at.present? && guest_challenge_expires_at > [at, Time.current].min
  end

  def verified?
    verified_at.present? && (user_id.present? || guest_challenge_passed_at.present?)
  end

  def abandoned_guest_challenge?(at: Time.current)
    return false unless guest_order_request?
    return false if verified_at.present? || guest_challenge_passed_at.present? || executed_at.present?
    return false unless %w[submitted blocked].include?(status)

    eligibility_time = [at, Time.current].min
    return false if guest_challenge_deliveries.where("send_lease_expires_at > ?", eligibility_time).exists?

    return true if status == "blocked" && guest_challenge_digest.blank?
    return !live_guest_challenge?(at: at) if guest_challenge_digest.present?

    created_at <= eligibility_time - GUEST_CHALLENGE_LIFETIME
  end

  def self.generate_guest_challenge_code
    SecureRandom.random_number(1_000_000).to_s.rjust(6, "0")
  end

  def issue_guest_challenge!(code:, credential:, now: Time.current)
    raise ArgumentError, "Only guest requests need an email challenge" if user_id.present?

    expires_at = [now + GUEST_CHALLENGE_LIFETIME, credential.expires_at].min
    return :expired unless expires_at > now

    update!(
      guest_challenge_digest: Digest::SHA256.hexdigest(code),
      guest_challenge_expires_at: expires_at,
      guest_challenge_attempts: 0,
      result: challenge_result.merge("guest_access_version" => credential.version,
        "guest_credential_expiry_bound" => true)
    )
    :issued
  end

  def verify_guest_challenge!(code)
    with_guest_challenge_locks do |locked_order|
      next false unless guest_challenge_verifiable_for?(locked_order)

      update!(guest_challenge_attempts: guest_challenge_attempts + 1)
      match = ActiveSupport::SecurityUtils.secure_compare(guest_challenge_digest,
        Digest::SHA256.hexdigest(code.to_s))
      if match
        normalized_email = self.class.normalize_guest_email(requester_email)
        update!(
          status: "verified",
          verified_at: Time.current,
          guest_challenge_digest: nil,
          guest_challenge_expires_at: nil,
          guest_challenge_passed_at: Time.current,
          verified_emails: [normalized_email],
          result: challenge_result.except("guest_access_version", "guest_credential_expiry_bound")
        )
      end
      match
    end == true
  end

  private

  def challenge_result
    result.is_a?(Hash) ? result : {}
  end

  def guest_challenge_deliveries
    MessageDelivery.where(privacy_request_id: id, template: GUEST_CHALLENGE_TEMPLATE)
  end

  def guest_challenge_verifiable_for?(locked_order)
    return false unless live_guest_challenge?

    normalized_requester = self.class.normalize_guest_email(requester_email)
    return false unless self.class.valid_guest_email?(normalized_requester)
    return false unless locked_order && locked_order.id == order_id
    return false unless locked_order.user_id.nil? && locked_order.retention_anonymized_at.nil? &&
      locked_order.guest_access_revoked_at.nil?
    return false unless self.class.normalize_guest_email(locked_order.buyer_email) == normalized_requester

    if challenge_result.key?("guest_access_version") || challenge_result.key?("guest_credential_expiry_bound")
      return false unless challenge_result["guest_credential_expiry_bound"] == true &&
        locked_order.guest_access_valid?(version: challenge_result["guest_access_version"])

      delivery = lock_guest_challenge_delivery
      return live_guest_challenge? && locked_order.guest_access_expires_at.future? &&
        accepted_guest_challenge_delivery?(delivery, destination: normalized_requester)
    end

    # An unversioned legacy code cannot distinguish any of the rotated links.
    return false unless locked_order.guest_access_version == GuestOrderAccess::INITIAL_VERSION

    deliveries = guest_challenge_deliveries.order(:id).limit(2).lock.to_a
    live_guest_challenge? && (locked_order.guest_access_expires_at.nil? || locked_order.guest_access_expires_at.future?) &&
      (deliveries.empty? || deliveries.one? && accepted_guest_challenge_delivery?(deliveries.first, destination: normalized_requester))
  end

  def subject_present
    errors.add(:base, "An account or verified guest order is required") unless user_id || order_id
  end
end

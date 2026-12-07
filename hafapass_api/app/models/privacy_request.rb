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
  EXTERNAL_CLEANUP_REVIEW_WINDOW = 7.days
  EXTERNAL_CLEANUP_LEASE_DURATION = 30.seconds
  # Lease tokens name their owner so confirmation recovery can invalidate an
  # abandoned initial run without superseding an operator's manual retry.
  EXTERNAL_CLEANUP_INITIAL_LEASE_PREFIX = "initial:"
  EXTERNAL_CLEANUP_MANUAL_LEASE_PREFIX = "manual:"
  EXTERNAL_CLEANUP_CLERK_STEP = "Clerk user deletion"
  EXTERNAL_CLEANUP_S3_STEP = "S3 upload deletion"
  EXTERNAL_CLEANUP_PROTECTED_S3_STEP = "Protected S3 upload"
  LEGACY_EXTERNAL_CLEANUP_STEPS = [
    EXTERNAL_CLEANUP_CLERK_STEP,
    EXTERNAL_CLEANUP_S3_STEP,
    EXTERNAL_CLEANUP_PROTECTED_S3_STEP
  ].freeze

  class GuestChallengeLockTimeout < StandardError; end

  belongs_to :user, optional: true
  belongs_to :order, optional: true
  belongs_to :verified_by, class_name: "User", optional: true
  belongs_to :executed_by, class_name: "User", optional: true
  has_many :external_cleanup_targets, class_name: "PrivacyExternalCleanupTarget",
    dependent: :restrict_with_exception

  self.filter_attributes += [:external_cleanup_lease_token]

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

  def external_cleanup_lease_active?(now: Time.current)
    external_cleanup_lease_token.present? &&
      external_cleanup_lease_expires_at.present? &&
      external_cleanup_lease_expires_at > now
  end

  def initial_external_cleanup_lease?
    external_cleanup_lease_token.to_s.start_with?(EXTERNAL_CLEANUP_INITIAL_LEASE_PREFIX)
  end

  def unresolved_external_cleanup?
    return false unless kind == "deletion" && executed_at.present?

    if association(:external_cleanup_targets).loaded?
      external_cleanup_targets.any?(&:unresolved?)
    else
      external_cleanup_targets.unresolved.exists?
    end
  end

  def external_cleanup_review_overdue?(now: Time.current)
    unresolved_external_cleanup? &&
      external_cleanup_review_at.present? &&
      external_cleanup_review_at <= now
  end

  def legacy_external_cleanup_steps(targets: nil)
    return [] unless kind == "deletion" && executed_at.present?

    steps = Array(challenge_result["manual_steps"]).map(&:to_s)
    known_targets = targets || external_cleanup_targets.to_a
    has_clerk_target = known_targets.any? { |target| target.target_kind == "clerk_user" }
    has_s3_target = known_targets.any? { |target| target.target_kind == "s3_upload" }

    missing = []
    missing << EXTERNAL_CLEANUP_CLERK_STEP if steps.include?(EXTERNAL_CLEANUP_CLERK_STEP) && !has_clerk_target
    missing << EXTERNAL_CLEANUP_S3_STEP if steps.include?(EXTERNAL_CLEANUP_S3_STEP) && !has_s3_target
    missing << EXTERNAL_CLEANUP_PROTECTED_S3_STEP if steps.include?(EXTERNAL_CLEANUP_PROTECTED_S3_STEP) && !has_s3_target
    missing
  end

  def external_cleanup_summary(now: Time.current, targets: nil)
    unless kind == "deletion" && executed_at.present?
      return {
        state: "none",
        retry_eligible: false,
        in_progress: false,
        review_at: nil,
        review_overdue: false,
        legacy_reference_missing: false,
        legacy_missing_steps: [],
        counts: { total: 0, pending: 0, failed: 0, uncertain: 0, held: 0, settled: 0 },
        providers: { clerk: nil, s3: nil }
      }
    end

    known_targets = targets || external_cleanup_targets.to_a
    legacy_steps = legacy_external_cleanup_steps(targets: known_targets)
    counts = {
      total: known_targets.size,
      pending: known_targets.count { |t| t.status == "pending" },
      failed: known_targets.count { |t| t.status == "failed" },
      uncertain: known_targets.count { |t| t.status == "uncertain" },
      held: known_targets.count { |t| t.status == "held" },
      settled: known_targets.count(&:settled?)
    }
    unresolved_count = counts[:total] - counts[:settled]
    in_progress = external_cleanup_lease_active?(now: now)
    handoff_active = confirmation_handoff_lease_active_for_summary?(now: now)
    review_at = unresolved_count.positive? ? external_cleanup_review_at : nil
    review_overdue = unresolved_count.positive? && review_at.present? && review_at <= now

    state = if known_targets.empty? && legacy_steps.empty?
      "none"
    elsif known_targets.empty? && legacy_steps.any?
      "legacy_reference_missing"
    elsif unresolved_count.zero? && legacy_steps.any?
      "legacy_reference_missing"
    elsif unresolved_count.zero?
      "settled"
    elsif in_progress
      "in_progress"
    elsif counts[:held] == unresolved_count
      "held"
    elsif counts[:failed].positive? || counts[:uncertain].positive?
      "action_required"
    else
      "pending"
    end

    {
      state: state,
      retry_eligible: unresolved_count.positive? && !in_progress && !handoff_active,
      in_progress: in_progress,
      review_at: review_at&.iso8601,
      review_overdue: review_overdue,
      legacy_reference_missing: legacy_steps.any?,
      legacy_missing_steps: legacy_steps,
      counts: counts,
      providers: {
        clerk: summarize_external_provider(
          known_targets.select { |t| t.target_kind == "clerk_user" },
          legacy_missing: legacy_steps.include?(EXTERNAL_CLEANUP_CLERK_STEP)
        ),
        s3: summarize_external_provider(
          known_targets.select { |t| t.target_kind == "s3_upload" },
          legacy_missing: legacy_steps.include?(EXTERNAL_CLEANUP_S3_STEP) ||
            legacy_steps.include?(EXTERNAL_CLEANUP_PROTECTED_S3_STEP)
        )
      }
    }
  end

  private

  def confirmation_handoff_lease_active_for_summary?(now: Time.current)
    return false unless challenge_result["confirmation_handoff_pending"] == true

    raw_expires_at = challenge_result["confirmation_handoff_lease_expires_at"]
    return false if raw_expires_at.blank?

    Time.iso8601(raw_expires_at.to_s) > now
  rescue ArgumentError
    false
  end

  def summarize_external_provider(provider_targets, legacy_missing:)
    if provider_targets.empty?
      return nil unless legacy_missing

      return {
        status: "legacy_reference_missing",
        total: 0,
        settled: 0,
        pending: 0,
        failed: 0,
        uncertain: 0,
        held: 0,
        attempts: 0,
        last_attempted_at: nil,
        last_outcome: nil,
        legacy_reference_missing: true
      }
    end

    settled = provider_targets.count(&:settled?)
    pending = provider_targets.count { |t| t.status == "pending" }
    failed = provider_targets.count { |t| t.status == "failed" }
    uncertain = provider_targets.count { |t| t.status == "uncertain" }
    held = provider_targets.count { |t| t.status == "held" }
    unresolved = provider_targets.size - settled
    status = if unresolved.zero?
      "settled"
    elsif failed.positive?
      "failed"
    elsif uncertain.positive?
      "uncertain"
    elsif held == unresolved
      "held"
    elsif pending.positive?
      "pending"
    else
      "uncertain"
    end
    latest_attempted = provider_targets.select { |t| t.last_attempted_at.present? }.max_by(&:last_attempted_at)

    {
      status: status,
      total: provider_targets.size,
      settled: settled,
      pending: pending,
      failed: failed,
      uncertain: uncertain,
      held: held,
      attempts: provider_targets.sum(&:attempt_count),
      last_attempted_at: latest_attempted&.last_attempted_at&.iso8601,
      last_outcome: latest_attempted&.last_outcome_code,
      legacy_reference_missing: legacy_missing
    }
  end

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

# frozen_string_literal: true

class SponsorClaim < ApplicationRecord
  LEASE_DURATION = 2.minutes

  belongs_to :sponsor_package
  belongs_to :sponsor_claim_link
  has_many :orders, dependent: :restrict_with_error

  enum :status, { processing: 0, rejected: 1, completed: 2 }, prefix: true

  validates :claim_key_digest, presence: true, format: { with: /\A[0-9a-f]{64}\z/ }
  validates :request_digest, presence: true, format: { with: /\A[0-9a-f]{64}\z/ }
  validates :recipient_count, numericality: { only_integer: true, greater_than_or_equal_to: 0 }

  def owns_lease?(digest)
    lease_owner_digest.present? && ActiveSupport::SecurityUtils.secure_compare(lease_owner_digest, digest)
  end

  def lease_expired?(at: Time.current)
    lease_expires_at.nil? || lease_expires_at <= at
  end

  def acquire_lease!(owner_digest, at: Time.current)
    if lease_owner_digest.present? && !lease_expired?(at: at) && !owns_lease?(owner_digest)
      return false
    end

    update!(lease_owner_digest: owner_digest, lease_expires_at: at + LEASE_DURATION)
    true
  end

  def release_lease!(owner_digest)
    return false if owner_digest.blank?

    updated = self.class.where(
      id: id,
      status: self.class.statuses[:processing],
      lease_owner_digest: owner_digest
    ).update_all(lease_owner_digest: nil, lease_expires_at: nil, updated_at: Time.current)

    if updated.positive?
      self.lease_owner_digest = nil
      self.lease_expires_at = nil
      true
    else
      false
    end
  end

  def complete!(receipt:, count:)
    update!(status: :completed, blind_receipt: receipt, recipient_count: count,
      lease_owner_digest: nil, lease_expires_at: nil)
  end

  def reject!
    update!(status: :rejected, lease_owner_digest: nil, lease_expires_at: nil)
  end
end

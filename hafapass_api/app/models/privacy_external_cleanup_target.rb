# frozen_string_literal: true

require_relative "../../config/encryption_configuration"

class PrivacyExternalCleanupTarget < ApplicationRecord
  class EncryptionUnavailable < StandardError; end

  TARGET_KINDS = %w[clerk_user s3_upload].freeze
  STATUSES = %w[pending failed uncertain held settled].freeze
  UNRESOLVED_STATUSES = %w[pending failed uncertain held].freeze
  OUTCOME_CODES = %w[
    attempt_started
    verified_deleted
    verified_absent
    not_configured
    provider_rejected
    permission_denied
    storage_error
    bucket_mismatch
    transport_timeout
    provider_uncertain
    storage_uncertain
    legal_hold
    deletion_disabled
    interrupted
  ].freeze
  SAFE_SERIALIZATION_FIELDS = %w[
    id
    target_kind
    status
    attempt_count
    last_attempted_at
    last_outcome_code
    settled_at
  ].freeze

  belongs_to :privacy_request

  encrypts :encrypted_reference
  encrypts :encrypted_hold_scope
  self.filter_attributes += [:encrypted_reference, :encrypted_hold_scope]

  scope :unresolved, -> { where.not(status: "settled") }
  scope :settled, -> { where(status: "settled") }
  scope :clerk_targets, -> { where(target_kind: "clerk_user") }
  scope :s3_targets, -> { where(target_kind: "s3_upload") }

  validates :target_kind, inclusion: { in: TARGET_KINDS }
  validates :target_slot, presence: true, length: { maximum: 64 }
  validates :status, inclusion: { in: STATUSES }
  validates :attempt_count, numericality: { only_integer: true, greater_than_or_equal_to: 0 }
  validates :last_outcome_code, inclusion: { in: OUTCOME_CODES }, allow_nil: true
  validate :reference_consistency

  def self.encryption_usable?(env: ENV, environment: Rails.env)
    EncryptionConfiguration.usable?(env: env, environment: environment)
  end

  def self.require_usable_encryption!(env: ENV, environment: Rails.env)
    return if encryption_usable?(env: env, environment: environment)

    raise EncryptionUnavailable,
      "Active Record encryption keys must be usable before recording external privacy cleanup references"
  end

  def self.create_clerk_target!(privacy_request:, clerk_id:, user_id:, hold_scope:)
    require_usable_encryption!
    raise ArgumentError, "Clerk ID is required" if clerk_id.blank?

    reference = {
      "clerk_id" => clerk_id.to_s,
      "user_id" => user_id
    }
    create!(
      privacy_request: privacy_request,
      target_kind: "clerk_user",
      target_slot: "clerk_user",
      status: "pending",
      encrypted_reference: JSON.generate(reference),
      encrypted_hold_scope: JSON.generate(normalize_hold_scope(hold_scope, privacy_request_id: privacy_request.id))
    )
  rescue ActiveRecord::Encryption::Errors::Base
    raise EncryptionUnavailable, "External privacy cleanup reference could not be encrypted"
  end

  def self.create_s3_target!(privacy_request:, upload:, hold_scope:)
    require_usable_encryption!
    bound_bucket = S3Service.bucket_from_public_url(upload.public_url) || S3Service.bucket
    reference = {
      "image_upload_receipt_id" => upload.id,
      "user_id" => upload.user_id,
      "organization_id" => upload.organization_id,
      "event_id" => upload.event_id,
      "final_key" => upload.final_key,
      "source_key" => upload.source_key,
      "public_url" => upload.public_url
    }
    reference["bucket"] = bound_bucket if bound_bucket.present?
    scoped_hold = normalize_hold_scope(
      hold_scope,
      privacy_request_id: privacy_request.id,
      extra_organization_ids: [upload.organization_id],
      extra_event_ids: [upload.event_id]
    )
    create!(
      privacy_request: privacy_request,
      target_kind: "s3_upload",
      target_slot: "s3_upload:#{upload.id}",
      status: "pending",
      encrypted_reference: JSON.generate(reference),
      encrypted_hold_scope: JSON.generate(scoped_hold)
    )
  rescue ActiveRecord::Encryption::Errors::Base
    raise EncryptionUnavailable, "External privacy cleanup reference could not be encrypted"
  end

  def self.normalize_hold_scope(scope, privacy_request_id:, extra_organization_ids: [], extra_event_ids: [])
    source = scope.is_a?(Hash) ? scope.transform_keys(&:to_s) : {}
    {
      "privacy_request_id" => Integer(privacy_request_id),
      "user_id" => source["user_id"]&.to_i,
      "order_ids" => Array(source["order_ids"]).filter_map { |id| Integer(id, exception: false) }.uniq.sort,
      "event_ids" => (Array(source["event_ids"]) + Array(extra_event_ids))
        .filter_map { |id| Integer(id, exception: false) }.uniq.sort,
      "organization_ids" => (Array(source["organization_ids"]) + Array(extra_organization_ids))
        .filter_map { |id| Integer(id, exception: false) }.uniq.sort,
      "buyer_emails" => Array(source["buyer_emails"]).filter_map { |email| email.to_s.strip.downcase.presence }.uniq.sort
    }
  end

  def settled?
    status == "settled"
  end

  def unresolved?
    !settled?
  end

  def decrypted_reference
    raw = encrypted_reference
    raise EncryptionUnavailable, "Encrypted cleanup reference is missing" if raw.blank?

    parsed = JSON.parse(raw)
    raise EncryptionUnavailable, "Encrypted cleanup reference is invalid" unless parsed.is_a?(Hash) && parsed.present?

    parsed
  rescue ActiveRecord::Encryption::Errors::Base, JSON::ParserError
    raise EncryptionUnavailable, "Encrypted cleanup reference could not be decrypted"
  end

  def decrypted_hold_scope
    raw = encrypted_hold_scope
    raise EncryptionUnavailable, "Encrypted hold scope is missing" if raw.blank?

    parsed = JSON.parse(raw)
    raise EncryptionUnavailable, "Encrypted hold scope is invalid" unless parsed.is_a?(Hash) && parsed.present?

    parsed
  rescue ActiveRecord::Encryption::Errors::Base, JSON::ParserError
    raise EncryptionUnavailable, "Encrypted hold scope could not be decrypted"
  end

  def raw_encrypted_column_present?(column)
    read_attribute_before_type_cast(column).present?
  end

  def as_json(options = nil)
    opts = options.is_a?(Hash) ? options.dup : {}
    opts[:only] = SAFE_SERIALIZATION_FIELDS unless opts.key?(:only) || opts.key?("only")
    super(opts)
  end

  private

  def reference_consistency
    ref_present = raw_encrypted_column_present?(:encrypted_reference)
    scope_present = raw_encrypted_column_present?(:encrypted_hold_scope)
    if settled?
      errors.add(:encrypted_reference, "must be cleared once settled") if ref_present
      errors.add(:encrypted_hold_scope, "must be cleared once settled") if scope_present
      errors.add(:settled_at, "must be present once settled") if settled_at.nil?
    else
      errors.add(:encrypted_reference, "must be present while unresolved") unless ref_present
      errors.add(:encrypted_hold_scope, "must be present while unresolved") unless scope_present
      errors.add(:settled_at, "must be blank while unresolved") if settled_at.present?
    end
  end
end

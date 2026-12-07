# frozen_string_literal: true

class ValidatePrivacyExternalCleanupConstraints < ActiveRecord::Migration[8.1]
  def up
    validate_check_constraint :privacy_requests, name: "privacy_requests_external_cleanup_lease_consistency"
    validate_foreign_key :privacy_external_cleanup_targets, :privacy_requests
    validate_check_constraint :privacy_external_cleanup_targets, name: "privacy_external_cleanup_targets_kind_valid"
    validate_check_constraint :privacy_external_cleanup_targets, name: "privacy_external_cleanup_targets_status_valid"
    validate_check_constraint :privacy_external_cleanup_targets, name: "privacy_external_cleanup_targets_attempt_count_non_negative"
    validate_check_constraint :privacy_external_cleanup_targets, name: "privacy_external_cleanup_targets_reference_consistency"
  end

  def down
    # Validation adds no schema objects. The preceding migration removes these checks and FK.
  end
end

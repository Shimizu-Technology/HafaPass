# frozen_string_literal: true

class RosterImportRow < ApplicationRecord
  OUTCOMES = %w[ready repeated already_issued excluded review invalid].freeze
  EMAIL_CHOICES = %w[use_email issue_without_email needs_resolution none].freeze
  CONTACT_HOLD_STATES = %w[unknown absent present suppressed].freeze
  REASON_CODES = %w[
    missing_email
    invalid_email
    duplicate_member_id
    duplicate_registration_number
    already_issued
    previously_voided
    conflicting_aliases
    possible_duplicate_name_email
    status_excluded
    status_unknown
    missing_name
    name_too_long
    control_characters
  ].freeze

  belongs_to :roster_import_preview
  belongs_to :event

  encrypts :display_name
  encrypts :email
  encrypts :academy
  encrypts :division
  encrypts :member_id_value
  encrypts :registration_number_value

  validates :row_number, numericality: { only_integer: true, greater_than_or_equal_to: 1 }
  validates :outcome, inclusion: { in: OUTCOMES }
  validates :email_choice, inclusion: { in: EMAIL_CHOICES }
  validates :contact_hold_state, inclusion: { in: CONTACT_HOLD_STATES }
  validates :source_scope, inclusion: { in: RosterImportPreview::SOURCE_SCOPES }
  validates :reason_code, inclusion: { in: REASON_CODES }, allow_nil: true
  validates :member_id_digest, length: { is: 64 }, allow_nil: true
  validates :registration_number_digest, length: { is: 64 }, allow_nil: true
  validates :contact_hold_digest, length: { is: 64 }, allow_nil: true
  validates :duplicate_of_row_number, numericality: { only_integer: true, greater_than_or_equal_to: 1 }, allow_nil: true
  validate :contact_hold_consistency

  def resolvable_for_no_email?
    %w[missing_email invalid_email].include?(reason_code) &&
      %w[review ready].include?(outcome) &&
      email.nil?
  end

  private

  def contact_hold_consistency
    case contact_hold_state
    when "suppressed"
      errors.add(:contact_hold_digest, "must be present when source contact is suppressed") if contact_hold_digest.blank?
      errors.add(:email, "must be blank when source contact is suppressed") if email.present?
    when "absent"
      errors.add(:contact_hold_digest, "must be blank when source contact is absent") if contact_hold_digest.present?
      errors.add(:email, "must be blank when source contact is absent") if email.present?
    when "present"
      errors.add(:contact_hold_digest, "must be blank when email is staged") if contact_hold_digest.present?
      errors.add(:email, "must be present when contact_hold_state is present") if email.blank?
    when "unknown"
      errors.add(:contact_hold_digest, "must be blank when contact_hold_state is unknown") if contact_hold_digest.present?
    end
  end
end
